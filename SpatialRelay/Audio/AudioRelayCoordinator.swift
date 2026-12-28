import CoreAudio
import Foundation

struct RelayDiscovery: Sendable {
    let capturableProcesses: [AudioProcessInfo]
    let outputDevice: OutputDeviceInfo?

    var activeCapturableProcesses: [AudioProcessInfo] {
        capturableProcesses.filter(\.isRunningOutput)
    }

    /// Distinct human-readable names of apps currently playing through the
    /// relay's capture path. Helpers of the same app collapse to one entry.
    var activeApplicationNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for process in activeCapturableProcesses {
            let name = process.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if seen.insert(name.lowercased()).inserted {
                names.append(name)
            }
        }
        return names
    }
}

struct RelayMetrics: Sendable {
    let peakLevel: Float
    let bufferedMilliseconds: Double
    let droppedFrameCount: UInt64
    /// True once capture has been proven and audio is being played through the
    /// spatial renderer. False while the unmuted probe is listening for sound.
    let isRelayingAudio: Bool
}

/// Safety rules for the universal tap.
///
/// A tap that captures every app is first created unmuted so a refused
/// permission or a broken capture never silences the Mac. Once a non-zero
/// sample proves the tap works, it is rebuilt muted and played through the
/// renderer. A muted tap is re-verified after every rebuild so a revoked
/// permission cannot leave the Mac silent.
enum CaptureSafetyPolicy {
    static let probeTimeoutMilliseconds: UInt64 = 6_000
    static let mutedVerificationTimeoutMilliseconds: UInt64 = 6_000

    enum Action: Equatable {
        case keepWaiting
        case timedOut
    }

    static func action(
        hasSignal: Bool,
        isMuted: Bool,
        isPlayingThroughTap: Bool,
        silentForMilliseconds: UInt64
    ) -> Action {
        guard !hasSignal, isPlayingThroughTap else { return .keepWaiting }
        let limit = isMuted ? mutedVerificationTimeoutMilliseconds : probeTimeoutMilliseconds
        return silentForMilliseconds >= limit ? .timedOut : .keepWaiting
    }
}

/// When an otherwise healthy pipeline must be rebuilt in place instead of
/// stopping: the exclusion set changed, or active apps switched to a different
/// tap device (the hidden AirPods Max USB route). Pauses, with nothing
/// playing, never churn the tap.
enum RelayRebuildPolicy {
    static func shouldRebuild(
        exclusionSetChanged: Bool,
        tapDeviceChanged: Bool,
        hasActiveCapturableProcess: Bool
    ) -> Bool {
        exclusionSetChanged || (tapDeviceChanged && hasActiveCapturableProcess)
    }
}

final class AudioRelayCoordinator: @unchecked Sendable {
    private struct PipelineSnapshot {
        let ownProcessID: AudioObjectID
        let plan: RelayTapPlan
        let output: OutputDeviceInfo
    }

    private let hardware = AudioHardwareClient()
    private let controlQueue = DispatchQueue(label: "com.spatializeall.app.audio-coordinator")
    private let controlQueueKey = DispatchSpecificKey<UInt8>()

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var capture: SRAudioCaptureBridge?
    private var player: SampleBufferPlayer?
    private var activeOutput: OutputDeviceInfo?
    private var activeExcludedProcessIDs = Set<AudioObjectID>()
    private var activeSampleRate: Double = 0
    private var lastCapturedFrameCount: UInt64 = 0
    private var stalledCaptureChecks = 0
    private var sampleRateMismatchStartTime: DispatchTime?
    private var silentWhilePlayingStart: DispatchTime?
    private var activePipelineID: UUID?
    private var isRelayingAudio = false
    private var failureHandler: (@Sendable (Error) -> Void)?
    private var isActive = false

    init() {
        controlQueue.setSpecific(key: controlQueueKey, value: 1)
    }

    deinit {
        _ = stop()
    }

    func discover() throws -> RelayDiscovery {
        try performSync {
            let processes = try hardware.audioProcesses()
            let ownID = try hardware.ownProcessObjectID()
            let plan = RelayTapPlanner.plan(
                processes: processes,
                ownProcessID: ownID,
                ownBundleIdentifier: AudioHardwareClient.ownBundleIdentifier
            )
            return RelayDiscovery(
                capturableProcesses: plan.capturableProcesses,
                outputDevice: try? hardware.defaultOutputDevice(for: plan.capturableProcesses)
            )
        }
    }

    @discardableResult
    func start(onFailure: @escaping @Sendable (Error) -> Void) throws -> RelayDiscovery {
        try performSync {
            failureHandler = onFailure
            do {
                return try startPipeline(muted: false, onFailure: onFailure)
            } catch {
                failureHandler = nil
                throw error
            }
        }
    }

    private func snapshot() throws -> PipelineSnapshot {
        let processes = try hardware.audioProcesses()
        let ownID = try hardware.ownProcessObjectID()
        let plan = RelayTapPlanner.plan(
            processes: processes,
            ownProcessID: ownID,
            ownBundleIdentifier: AudioHardwareClient.ownBundleIdentifier
        )
        return PipelineSnapshot(
            ownProcessID: ownID,
            plan: plan,
            output: try hardware.defaultOutputDevice(for: plan.capturableProcesses)
        )
    }

    private func startPipeline(
        muted: Bool,
        onFailure: @escaping @Sendable (Error) -> Void
    ) throws -> RelayDiscovery {
        if let cleanupFailure = stopPipeline() {
            throw cleanupFailure
        }

        #if !arch(arm64)
        throw RelayError.unsupportedMac
        #endif

        let snapshot = try snapshot()
        let plan = snapshot.plan
        let output = snapshot.output
        guard plan.excludedProcessIDs.contains(snapshot.ownProcessID) else {
            throw RelayError.cannotExcludeOwnAudio
        }

        do {
            tapID = try hardware.createTap(
                excludingProcessIDs: plan.excludedProcessIDs,
                excludingBundleIdentifiers: plan.excludedBundleIdentifiers,
                outputDevice: output,
                muted: muted
            )
            let format = try hardware.tapFormat(tapID)
            guard format.mSampleRate.isFinite,
                  format.mSampleRate >= 1,
                  format.mSampleRate <= Double(Int32.max) else {
                throw RelayError.unsupportedTapFormat("invalid sample rate \(format.mSampleRate)")
            }
            guard abs(format.mSampleRate - output.sampleRate) <= 0.5 else {
                throw RelayError.unsupportedTapFormat(
                    "the tap is \(Int(format.mSampleRate.rounded())) Hz but the output is \(Int(output.sampleRate.rounded())) Hz"
                )
            }
            let uid = try hardware.tapUID(tapID)
            aggregateID = try hardware.createAggregateDevice(tapUID: uid)

            let capture = SRAudioCaptureBridge()
            let pipelineID = UUID()
            var player: SampleBufferPlayer?
            if muted {
                player = try SampleBufferPlayer(
                    capture: capture,
                    sampleRate: format.mSampleRate,
                    outputDeviceID: output.id,
                    outputDeviceUID: output.uid
                ) { [weak self] error in
                    guard let self else { return }
                    self.controlQueue.async { [weak self] in
                        guard let self, self.isActive, self.activePipelineID == pipelineID else { return }
                        // Flush playback before stopping the tap, then immediately release
                        // the muted tap so direct app audio is restored.
                        let cleanupFailure = self.stopPipeline()
                        DispatchQueue.main.async {
                            onFailure(cleanupFailure ?? error)
                        }
                    }
                }
            }

            self.capture = capture
            self.player = player

            do {
                try capture.startCapturingDevice(aggregateID, format: format)
            } catch {
                throw RelayError.captureFailed(error.localizedDescription)
            }
            player?.start()

            activeOutput = output
            activeExcludedProcessIDs = Set(plan.excludedProcessIDs)
            activeSampleRate = format.mSampleRate
            lastCapturedFrameCount = capture.capturedFrameCount
            stalledCaptureChecks = 0
            sampleRateMismatchStartTime = nil
            silentWhilePlayingStart = nil
            activePipelineID = pipelineID
            isRelayingAudio = muted
            isActive = true

            return RelayDiscovery(capturableProcesses: plan.capturableProcesses, outputDevice: output)
        } catch {
            let startupFailure = error
            if let cleanupFailure = tearDownPipeline() {
                throw cleanupFailure
            }
            throw startupFailure
        }
    }

    @discardableResult
    func stop() -> Error? {
        performSync {
            failureHandler = nil
            return stopPipeline()
        }
    }

    private func stopPipeline() -> Error? {
        isActive = false
        activePipelineID = nil
        isRelayingAudio = false
        return tearDownPipeline()
    }

    private func rebuildPipeline(muted: Bool) -> Error? {
        guard let failureHandler else {
            return RelayError.captureFailed("the relay has no failure handler")
        }
        do {
            _ = try startPipeline(muted: muted, onFailure: failureHandler)
            return nil
        } catch {
            return error
        }
    }

    func metrics() -> RelayMetrics {
        performSync {
            guard isRelayingAudio, let capture, let player, activeSampleRate > 0 else {
                return RelayMetrics(
                    peakLevel: 0,
                    bufferedMilliseconds: 0,
                    droppedFrameCount: 0,
                    isRelayingAudio: false
                )
            }
            let buffered = player.bufferedMilliseconds()
            return RelayMetrics(
                peakLevel: capture.peakLevel,
                bufferedMilliseconds: buffered,
                droppedFrameCount: capture.droppedFrameCount,
                isRelayingAudio: true
            )
        }
    }

    /// The relay safely stops on route changes, which need a new device-scoped
    /// tap and renderer. It rebuilds in place for capture-proof promotion,
    /// newly launched native-spatial apps, and AirPods Max hidden-USB routing.
    func healthFailure() -> Error? {
        performSync {
            healthFailureLocked()
        }
    }

    private func healthFailureLocked() -> Error? {
        guard isActive, let activeOutput, let capture else { return nil }
        let isWithinGrace = player?.isWithinOutputReconfigurationGracePeriod() == true

        guard capture.isCapturing else {
            return RelayError.captureFailed("the Core Audio callback stopped")
        }

        do {
            let processes = try hardware.audioProcesses()
            let ownID = try hardware.ownProcessObjectID()
            let plan = RelayTapPlanner.plan(
                processes: processes,
                ownProcessID: ownID,
                ownBundleIdentifier: AudioHardwareClient.ownBundleIdentifier
            )
            let output = try hardware.defaultOutputDevice(for: plan.capturableProcesses)

            if output.id != activeOutput.id || output.uid != activeOutput.uid {
                // The renderer is pinned to the original UID. A different
                // default device needs a fresh start; continuing could send
                // audio to the old route.
                return RelayError.rendererFailed("the default output route changed; start the relay again to use \(output.name)")
            }

            if abs(output.sampleRate - activeOutput.sampleRate) > 0.5 {
                if let sampleRateMismatchStartTime {
                    if !isWithinGrace,
                       elapsedMilliseconds(since: sampleRateMismatchStartTime) > OutputReconfigurationGrace.durationMilliseconds {
                        return RelayError.rendererFailed("the output sample rate changed")
                    }
                } else {
                    sampleRateMismatchStartTime = .now()
                }
            } else {
                sampleRateMismatchStartTime = nil
            }

            if isWithinGrace {
                // A spatial-output transition can briefly suspend the HAL
                // callback. Begin stall, silence, and rebuild detection after
                // the bounded grace rather than spending its budget.
                lastCapturedFrameCount = capture.capturedFrameCount
                stalledCaptureChecks = 0
                silentWhilePlayingStart = nil
                return nil
            }

            // Probing keeps the ring empty so continuous silence cannot fill
            // it before the first audible sample arrives.
            if !isRelayingAudio {
                _ = capture.discardFrames(maximumFrameCount: UInt32.max)
            }

            let playing = RelayTapPlanner.playingProcesses(
                throughTapDevice: output.tapDeviceID,
                in: plan.capturableProcesses
            )
            let hasSignal = capture.hasReceivedSignal

            // Rebuild when the exclusion set changes (a native-spatial app or
            // WebKit helper launched or exited) or when active apps begin
            // playing through different routing, such as the hidden AirPods
            // Max USB device. Keep the current tap while nothing is playing so
            // pauses do not churn the pipeline.
            let exclusionsChanged = Set(plan.excludedProcessIDs) != activeExcludedProcessIDs
            let tapDeviceChanged = output.tapDeviceUID != activeOutput.tapDeviceUID
            let hasActiveCapturable = !plan.activeCapturableProcesses.isEmpty
            if RelayRebuildPolicy.shouldRebuild(
                exclusionSetChanged: exclusionsChanged,
                tapDeviceChanged: tapDeviceChanged,
                hasActiveCapturableProcess: hasActiveCapturable
            ) {
                // If this probe already proved capture, carry that proof into
                // the rebuilt tap and start relaying instead of probing again.
                return rebuildPipeline(muted: isRelayingAudio || hasSignal)
            }

            if !isRelayingAudio {
                if hasSignal {
                    // Capture is proven. Rebuild muted and start rendering.
                    return rebuildPipeline(muted: true)
                }
                let elapsed = updateSilenceTimer(
                    hasSignal: false,
                    isPlayingThroughTap: !playing.isEmpty
                )
                if CaptureSafetyPolicy.action(
                    hasSignal: false,
                    isMuted: false,
                    isPlayingThroughTap: !playing.isEmpty,
                    silentForMilliseconds: elapsed
                ) == .timedOut {
                    return RelayError.audioCaptureNotReceiving
                }
                return nil
            }

            // Every muted pipeline is verified too: if a revoked permission or
            // broken capture leaves it silent while audio plays, fail quickly
            // so teardown restores direct audio.
            let elapsed = updateSilenceTimer(
                hasSignal: hasSignal,
                isPlayingThroughTap: !playing.isEmpty
            )
            if CaptureSafetyPolicy.action(
                hasSignal: hasSignal,
                isMuted: true,
                isPlayingThroughTap: !playing.isEmpty,
                silentForMilliseconds: elapsed
            ) == .timedOut {
                return RelayError.audioCaptureNotReceiving
            }

            if !playing.isEmpty {
                let capturedFrameCount = capture.capturedFrameCount
                if capturedFrameCount == lastCapturedFrameCount {
                    stalledCaptureChecks += 1
                } else {
                    lastCapturedFrameCount = capturedFrameCount
                    stalledCaptureChecks = 0
                }
                if stalledCaptureChecks >= 6 {
                    return RelayError.captureFailed("the Core Audio tap stopped delivering frames")
                }
            } else {
                lastCapturedFrameCount = capture.capturedFrameCount
                stalledCaptureChecks = 0
            }
        } catch {
            if isWithinGrace {
                return nil
            }
            return error
        }
        return nil
    }

    private func updateSilenceTimer(hasSignal: Bool, isPlayingThroughTap: Bool) -> UInt64 {
        guard !hasSignal, isPlayingThroughTap else {
            silentWhilePlayingStart = nil
            return 0
        }
        let start: DispatchTime
        if let existing = silentWhilePlayingStart {
            start = existing
        } else {
            let now = DispatchTime.now()
            silentWhilePlayingStart = now
            start = now
        }
        return elapsedMilliseconds(since: start)
    }

    private func tearDownPipeline() -> Error? {
        // Order matters: discard queued relay audio, stop reading (which un-mutes
        // captured apps), then destroy the aggregate device and process tap.
        var cleanupProblems: [String] = []

        player?.stop()
        player = nil

        var callbackWasDestroyed = true
        if let capture {
            do {
                try capture.stop()
            } catch {
                cleanupProblems.append(error.localizedDescription)
                callbackWasDestroyed = !capture.isCapturing
                let unmuteStatus = hardware.unmuteTap(tapID)
                if unmuteStatus != noErr {
                    cleanupProblems.append(
                        "Unmuting the process tap failed (\(CoreAudioFailure.describe(unmuteStatus)))"
                    )
                }
            }
        }

        // Keep the bridge and its HAL objects alive when its IOProc is still
        // registered. A later Stop (or app teardown) can safely retry it.
        if callbackWasDestroyed {
            self.capture = nil

            let aggregateStatus = hardware.destroyAggregateDevice(aggregateID)
            if aggregateStatus == noErr {
                aggregateID = kAudioObjectUnknown
            } else {
                cleanupProblems.append(
                    "Destroying the private tap device failed (\(CoreAudioFailure.describe(aggregateStatus)))"
                )
            }

            // Do not remove a tap while an aggregate device still references it.
            if aggregateID == kAudioObjectUnknown {
                let tapStatus = hardware.destroyTap(tapID)
                if tapStatus == noErr {
                    tapID = kAudioObjectUnknown
                } else {
                    cleanupProblems.append(
                        "Destroying the process tap failed (\(CoreAudioFailure.describe(tapStatus)))"
                    )
                    let unmuteStatus = hardware.unmuteTap(tapID)
                    if unmuteStatus != noErr {
                        cleanupProblems.append(
                            "Unmuting the retained process tap failed (\(CoreAudioFailure.describe(unmuteStatus)))"
                        )
                    }
                }
            } else {
                _ = hardware.unmuteTap(tapID)
            }
        }

        activeOutput = nil
        activeExcludedProcessIDs.removeAll()
        activeSampleRate = 0
        lastCapturedFrameCount = 0
        stalledCaptureChecks = 0
        sampleRateMismatchStartTime = nil
        silentWhilePlayingStart = nil
        isRelayingAudio = false

        guard !cleanupProblems.isEmpty else { return nil }
        return RelayError.cleanupFailed(cleanupProblems.joined(separator: "; "))
    }

    private func performSync<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil {
            return try work()
        }
        return try controlQueue.sync(execute: work)
    }

    private func elapsedMilliseconds(since time: DispatchTime) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let then = time.uptimeNanoseconds
        guard now >= then else { return 0 }
        return (now - then) / 1_000_000
    }
}
