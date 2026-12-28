import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

enum OutputReconfigurationGrace {
    static let durationMilliseconds: UInt64 = 5_000
    static let durationNanoseconds = durationMilliseconds * 1_000_000

    static func contains(
        startUptimeNanoseconds: UInt64,
        nowUptimeNanoseconds: UInt64
    ) -> Bool {
        guard nowUptimeNanoseconds >= startUptimeNanoseconds else { return true }
        return nowUptimeNanoseconds - startUptimeNanoseconds <= durationNanoseconds
    }
}

/// Frame budget for pacing the live renderer against its own playback clock.
///
/// The renderer silently drops buffers submitted less than the output device's
/// reported delay ahead of the clock, so a small fixed software buffer cannot
/// work. Instead, buffers are scheduled a device-delay plus safety margin ahead
/// of the clock, and the capture ring only holds what arrives between pumps.
struct PlaybackLeadPlan: Equatable, Sendable {
    /// Device-reported delay scaled to the capture sample rate. Zero when the
    /// device could not be queried.
    let reportedDelayFrames: Int64
    /// Nominal capture burst size (at least ten milliseconds), scaled to the
    /// capture sample rate.
    let ioBufferFrames: Int64
    /// Presentation-time lead held ahead of the playback clock.
    let targetLeadFrames: Int64
    /// Below this lead, newly queued buffers risk being dropped by the output
    /// device and the timeline is realigned.
    let lateFloorFrames: Int64
    /// Capture frames retained while the renderer clock is held.
    let holdRingFrames: Int64
    /// Capture frames retained while parked before (re)starting the clock.
    let launchRingFrames: Int64
    /// Normal total of capture ring plus renderer lead, in frames.
    let normalTotalFrames: Int64
    /// Above this total pending audio, stale capture frames are discarded.
    let drainTriggerFrames: Int64
}

enum PlaybackLeadPolicy {
    /// Extra lead above the reported device delay. Spatialize Stereo in Fixed
    /// mode needs roughly 35-50 ms; this covers pump and clock jitter too.
    static let marginMilliseconds = 60.0
    /// Built-in outputs play later than their reported delay.
    static let builtInExtraMilliseconds = 50.0
    /// Restart the timeline if the reported device delay moves by more than this.
    static let latencyJumpMilliseconds = 20.0
    /// A smaller lead than target minus this slack is treated as late.
    static let lateSlackMilliseconds = 30.0
    static let fallbackWirelessMilliseconds = 500.0
    static let fallbackWiredMilliseconds = 250.0
    static let minimumBatchMilliseconds = 10.0
    static let holdRingExtraMilliseconds = 10.0
    static let drainSlackMilliseconds = 5.0
    static let latencyRefreshMilliseconds: UInt64 = 500
    static let clockHoldMilliseconds: UInt64 = 20
    static let clockHoldTimeoutMilliseconds: UInt64 = 5_000

    static func isWirelessTransport(_ transportType: UInt32?) -> Bool {
        guard let transportType else { return true }
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth,
             kAudioDeviceTransportTypeBluetoothLE,
             kAudioDeviceTransportTypeAirPlay:
            return true
        default:
            return false
        }
    }

    static func plan(sampleRate: Double, latency: OutputLatencyInfo?) -> PlaybackLeadPlan {
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        func frames(_ milliseconds: Double) -> Int64 {
            max(1, Int64((rate * milliseconds / 1_000).rounded()))
        }

        let margin = frames(marginMilliseconds)
        let lateSlack = frames(lateSlackMilliseconds)
        let minimumBatch = frames(minimumBatchMilliseconds)

        var reported: Int64 = 0
        var ioBuffer = minimumBatch
        if let latency,
           latency.deviceSampleRate.isFinite,
           latency.deviceSampleRate > 0,
           latency.ioBufferFrames > 0 {
            let scale = rate / latency.deviceSampleRate
            let total = Int64(latency.deviceLatencyFrames)
                + Int64(latency.safetyOffsetFrames)
                + Int64(latency.ioBufferFrames)
                + Int64(latency.streamLatencyFrames)
            reported = Int64((Double(total) * scale).rounded())
            ioBuffer = max(minimumBatch, Int64((Double(latency.ioBufferFrames) * scale).rounded()))
        }

        let builtInExtra = latency?.transportType == kAudioDeviceTransportTypeBuiltIn
            ? frames(builtInExtraMilliseconds)
            : 0

        let targetLead: Int64
        if reported > 0 {
            targetLead = reported + builtInExtra + margin
        } else {
            // The query failed or returned no delay: use conservative floors.
            let fallback = isWirelessTransport(latency?.transportType)
                ? fallbackWirelessMilliseconds
                : fallbackWiredMilliseconds
            targetLead = frames(fallback)
        }

        let normalTotal = targetLead + ioBuffer
        return PlaybackLeadPlan(
            reportedDelayFrames: reported,
            ioBufferFrames: ioBuffer,
            targetLeadFrames: targetLead,
            lateFloorFrames: max(0, targetLead - lateSlack),
            holdRingFrames: ioBuffer + frames(holdRingExtraMilliseconds),
            launchRingFrames: ioBuffer,
            normalTotalFrames: normalTotal,
            drainTriggerFrames: normalTotal + frames(drainSlackMilliseconds)
        )
    }
}

enum RendererRecoveryTimeline {
    static func hasPlaybackProgress(
        currentTime: CMTime,
        rate: Double,
        segmentStartFrame: Int64,
        timescale: CMTimeScale
    ) -> Bool {
        guard timescale > 0, currentTime.isNumeric, abs(rate - 1) < 0.000_1 else { return false }
        return CMTimeCompare(currentTime, CMTime(value: segmentStartFrame, timescale: timescale)) > 0
    }

    static func isPaused(
        currentTime: CMTime,
        rate: Double,
        targetFrame: Int64,
        timescale: CMTimeScale
    ) -> Bool {
        guard timescale > 0, currentTime.isNumeric, abs(rate) < 0.000_1 else { return false }
        return CMTimeCompare(currentTime, CMTime(value: targetFrame, timescale: timescale)) == 0
    }

    static func bufferedFrameCount(
        currentTime: CMTime,
        segmentStartFrame: Int64,
        nextFrame: Int64,
        timescale: CMTimeScale
    ) -> Int64 {
        guard nextFrame > segmentStartFrame else { return 0 }
        guard timescale > 0, currentTime.isNumeric else { return nextFrame - segmentStartFrame }
        let playhead = CMTimeConvertScale(currentTime, timescale: timescale, method: .roundTowardZero)
        guard playhead.isNumeric else { return nextFrame - segmentStartFrame }
        return nextFrame - min(nextFrame, max(segmentStartFrame, playhead.value))
    }

    static func restartFrame(
        currentTime: CMTime,
        suggestedFlushTime: CMTime?,
        timescale: CMTimeScale,
        fallbackFrame: Int64
    ) -> Int64 {
        guard timescale > 0 else { return max(0, fallbackFrame) }

        let candidates = [currentTime, suggestedFlushTime]
            .compactMap { $0 }
            .filter(\.isNumeric)
            .map {
                CMTimeConvertScale(
                    $0,
                    timescale: timescale,
                    method: .roundTowardPositiveInfinity
                )
            }
            .filter(\.isNumeric)
            .map(\.value)

        return max(0, candidates.max() ?? fallbackFrame)
    }
}

final class SampleBufferPlayer: @unchecked Sendable {
    typealias FailureHandler = @Sendable (Error) -> Void
    private static let maximumChunkFrames: UInt32 = 1_024

    private let capture: SRAudioCaptureBridge
    private let outputDeviceID: AudioDeviceID
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let serializationQueue = DispatchQueue(
        label: "com.spatializeall.app.sample-buffer-player",
        qos: .userInitiated
    )
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let factory: PCMSampleBufferFactory
    private let sampleRate: Double
    private let timeScale: CMTimeScale
    private let onFailure: FailureHandler

    private var latencySample: OutputLatencyInfo?
    private var lastLatencyRefreshTime: DispatchTime?
    private var leadPlan: PlaybackLeadPlan
    private var timer: DispatchSourceTimer?
    private var notificationTokens: [NSObjectProtocol] = []
    /// Presentation timestamp of the next captured frame to enqueue while the
    /// timeline is parked, or the end of enqueued audio while it is running.
    private var nextFrame: Int64 = 0
    /// Frame at which the current clock segment started; used for recovery
    /// progress confirmation and buffered-frame reporting.
    private var segmentStartFrame: Int64 = 0
    /// Frame at which a stopped clock is parked before the next launch.
    private var parkedBaseFrame: Int64 = 0
    private var enqueuedFrameCount: Int64 = 0
    private var timelineIsRunning = false
    private var lastPlayheadFrame: Int64?
    private var lastPlayheadChangeTime: DispatchTime?
    private var backpressureStartTime: DispatchTime?
    private var pauseTransitionStartTime: DispatchTime?
    private var pauseTransitionTargetFrame: Int64 = 0
    private var lastRendererConfigurationChangeTime: DispatchTime?
    private var rendererRecoveryIsActive = false
    private var formatRecoveryStartTime: DispatchTime?
    private var capturedFramesAtFormatMismatch: UInt64 = 0
    private var observedFormatMismatchCount: UInt64 = 0
    private var failureWasDelivered = false
    private var isStarted = false

    init(
        capture: SRAudioCaptureBridge,
        sampleRate: Double,
        outputDeviceID: AudioDeviceID,
        outputDeviceUID: String,
        onFailure: @escaping FailureHandler
    ) throws {
        let roundedRate = sampleRate.rounded()
        guard roundedRate > 0, roundedRate <= Double(Int32.max) else {
            throw RelayError.unsupportedTapFormat("invalid sample rate \(sampleRate)")
        }
        self.capture = capture
        self.sampleRate = sampleRate
        self.timeScale = CMTimeScale(roundedRate)
        self.outputDeviceID = outputDeviceID
        self.onFailure = onFailure
        self.factory = try PCMSampleBufferFactory(sampleRate: sampleRate)
        let sample = OutputLatencyReader.read(deviceID: outputDeviceID)
        self.latencySample = sample
        self.leadPlan = PlaybackLeadPolicy.plan(sampleRate: sampleRate, latency: sample)
        renderer.audioOutputDeviceUniqueID = outputDeviceUID
        // Playback always runs at 1x. No pitch correction is needed for this
        // live PCM stream, so avoid the default speech time-stretch algorithm.
        renderer.audioTimePitchAlgorithm = .varispeed
        serializationQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    func start() {
        performSync {
            guard !isStarted else { return }
            isStarted = true
            failureWasDelivered = false
            nextFrame = 0
            segmentStartFrame = 0
            parkedBaseFrame = 0
            enqueuedFrameCount = 0
            timelineIsRunning = false
            lastPlayheadFrame = nil
            lastPlayheadChangeTime = nil
            backpressureStartTime = nil
            pauseTransitionStartTime = nil
            pauseTransitionTargetFrame = 0
            lastRendererConfigurationChangeTime = nil
            rendererRecoveryIsActive = false
            formatRecoveryStartTime = nil
            capturedFramesAtFormatMismatch = 0
            observedFormatMismatchCount = 0

            // Query the device before the renderer starts; the first HAL query
            // can be slow while the renderer is still spinning up.
            if let sample = OutputLatencyReader.read(deviceID: outputDeviceID) {
                latencySample = sample
            }
            leadPlan = PlaybackLeadPolicy.plan(sampleRate: sampleRate, latency: latencySample)
            lastLatencyRefreshTime = .now()

            // Audio-only renderers default to multichannel spatialization. This explicit
            // opt-in is what makes ordinary two-channel PCM eligible for Spatialize Stereo.
            renderer.allowedAudioSpatializationFormats = .monoAndStereo
            renderer.volume = 1
            // The pump paces against the clock itself, so the clock must run as
            // soon as the first buffer is scheduled ahead of the playhead.
            synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
            synchronizer.addRenderer(renderer)
            synchronizer.setRate(0, time: .zero)
            pauseTransitionStartTime = .now()
            pauseTransitionTargetFrame = 0

            installRendererObservers()

            let timer = DispatchSource.makeTimerSource(queue: serializationQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                self?.pump()
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        performSync {
            guard isStarted else { return }
            isStarted = false

            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil

            synchronizer.setRate(0, time: .invalid)
            renderer.flush()
            synchronizer.removeRenderer(renderer, at: .invalid, completionHandler: nil)
            removeRendererObservers()

            timelineIsRunning = false
            nextFrame = 0
            segmentStartFrame = 0
            parkedBaseFrame = 0
            enqueuedFrameCount = 0
            lastPlayheadFrame = nil
            lastPlayheadChangeTime = nil
            backpressureStartTime = nil
            pauseTransitionStartTime = nil
            pauseTransitionTargetFrame = 0
            lastRendererConfigurationChangeTime = nil
            rendererRecoveryIsActive = false
            formatRecoveryStartTime = nil
            capturedFramesAtFormatMismatch = 0
            observedFormatMismatchCount = 0
        }
    }

    /// The renderer owns output-mode changes, while the coordinator owns route
    /// health. Exposing only this bounded grace prevents a normal Spatial Audio
    /// reconfiguration from being mistaken for a disconnected device.
    func isWithinOutputReconfigurationGracePeriod() -> Bool {
        performSync {
            guard let start = lastRendererConfigurationChangeTime else { return false }
            return OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: start.uptimeNanoseconds,
                nowUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
        }
    }

    /// Software queue occupancy only; Bluetooth and device latency are not
    /// observable here and must not be presented as an end-to-end measurement.
    func bufferedMilliseconds() -> Double {
        performSync {
            guard isStarted else { return 0 }
            let rendererFrames = timelineIsRunning
                ? RendererRecoveryTimeline.bufferedFrameCount(
                    currentTime: synchronizer.currentTime(),
                    segmentStartFrame: segmentStartFrame,
                    nextFrame: nextFrame,
                    timescale: timeScale
                )
                : enqueuedFrameCount
            return (Double(capture.availableFrameCount) + Double(rendererFrames)) / sampleRate * 1_000
        }
    }

    private func pump() {
        guard isStarted && !failureWasDelivered else { return }

        if renderer.status == .failed {
            // AVQueuedSampleBufferRenderingStatus.failed is terminal. Normal
            // spatial-output changes are handled by the notifications below;
            // retaining the muted tap for five seconds cannot recover a
            // renderer that has actually entered this state.
            deliverFailure(RelayError.rendererFailed(renderer.error?.localizedDescription ?? "unknown renderer error"))
            return
        }

        let mismatchCount = capture.formatMismatchCount
        if mismatchCount > observedFormatMismatchCount {
            observedFormatMismatchCount = mismatchCount
            if formatRecoveryStartTime == nil {
                recoverRendererAfterConfigurationChange()
                formatRecoveryStartTime = .now()
                capturedFramesAtFormatMismatch = capture.capturedFrameCount
            }
        }
        if let formatRecoveryStartTime {
            if capture.capturedFrameCount > capturedFramesAtFormatMismatch {
                self.formatRecoveryStartTime = nil
            } else if elapsedMilliseconds(since: formatRecoveryStartTime) > OutputReconfigurationGrace.durationMilliseconds {
                deliverFailure(RelayError.captureFailed("the tap buffer layout did not recover after the output change"))
                return
            } else {
                return
            }
        }

        if capture.droppedFrameCount > 0 {
            deliverFailure(RelayError.captureFailed("the live audio buffer overflowed"))
            return
        }

        if refreshLatencyIfNeeded() {
            recoverRendererAfterConfigurationChange()
            return
        }
        let plan = leadPlan

        if rendererRecoveryIsActive, timelineIsRunning {
            var currentTime = CMTime.invalid
            var currentRate = Double.nan
            CMTimebaseGetTimeAndRate(synchronizer.timebase, timeOut: &currentTime, rateOut: &currentRate)
            if RendererRecoveryTimeline.hasPlaybackProgress(
                currentTime: currentTime,
                rate: currentRate,
                segmentStartFrame: segmentStartFrame,
                timescale: timeScale
            ) {
                rendererRecoveryIsActive = false
            }
        }

        let isWithinRecoveryWindow = lastRendererConfigurationChangeTime.map {
            OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: $0.uptimeNanoseconds,
                nowUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
            )
        } ?? false
        if rendererRecoveryIsActive, !isWithinRecoveryWindow {
            if !timelineIsRunning, enqueuedFrameCount == 0,
               capture.availableFrameCount == 0, pauseTransitionStartTime == nil {
                // An idle, successfully paused renderer needs no PCM to recover.
                rendererRecoveryIsActive = false
            } else {
                deliverFailure(RelayError.rendererFailed("the output did not recover after its configuration changed"))
                return
            }
        }

        // The public rate property changes synchronously, before the timebase
        // applies setRate(_:time:). Check both the actual rate and anchor time
        // before queueing PCM against a parked or restarted timeline.
        if let pauseTransitionStartTime {
            var currentTime = CMTime.invalid
            var currentRate = Double.nan
            CMTimebaseGetTimeAndRate(synchronizer.timebase, timeOut: &currentTime, rateOut: &currentRate)
            if RendererRecoveryTimeline.isPaused(
                currentTime: currentTime,
                rate: currentRate,
                targetFrame: pauseTransitionTargetFrame,
                timescale: timeScale
            ) {
                self.pauseTransitionStartTime = nil
            } else if elapsedMilliseconds(since: pauseTransitionStartTime) > OutputReconfigurationGrace.durationMilliseconds {
                deliverFailure(RelayError.rendererFailed("the render timeline did not pause"))
                return
            } else {
                trimRing(to: plan.launchRingFrames)
                return
            }
        }

        if !timelineIsRunning {
            trimRing(to: plan.launchRingFrames)
            launchTimelineIfPossible(plan: plan)
            return
        }

        guard let playhead = playheadFrame() else { return }

        updateClockTracking(playhead: playhead)
        let clockHeld = isClockHeld()
        if clockHeld, millisecondsSincePlayheadAdvance() > PlaybackLeadPolicy.clockHoldTimeoutMilliseconds {
            deliverFailure(RelayError.rendererFailed("the output stopped advancing its clock"))
            return
        }

        if clockHeld {
            // While the renderer holds its clock, queued lead cannot play.
            // Keep only fresh capture frames so a long hold does not turn into
            // permanent delay once the clock resumes.
            trimRing(to: plan.holdRingFrames)
        } else {
            let lead = nextFrame - playhead
            let totalPending = Int64(capture.availableFrameCount) + max(0, lead)
            if totalPending > plan.drainTriggerFrames {
                let excess = totalPending - plan.normalTotalFrames
                let drop = min(Int64(capture.availableFrameCount), max(0, excess))
                discardFrames(drop)
            }
        }

        // A buffer submitted less than the device's reported delay ahead of the
        // clock is dropped by the output device. If pump delay or a clock jump
        // pushed us below the safe floor, realign the timeline and drop the
        // equivalent stale capture frames so latency returns to the target.
        if nextFrame < playhead + plan.lateFloorFrames {
            let targetFrame = playhead + plan.targetLeadFrames
            let deficit = max(0, targetFrame - nextFrame)
            nextFrame = targetFrame
            discardFrames(min(Int64(capture.availableFrameCount), deficit))
        }

        var receivedData = false
        let feedLimit = playhead + plan.targetLeadFrames
        while nextFrame < feedLimit,
              renderer.isReadyForMoreMediaData,
              let chunk = capture.dequeueChunk(withMaximumFrameCount: Self.maximumChunkFrames) {
            do {
                try enqueue(chunk: chunk, atFrame: nextFrame)
                nextFrame += Int64(chunk.frameCount)
                enqueuedFrameCount += Int64(chunk.frameCount)
                receivedData = true
            } catch {
                deliverFailure(error)
                return
            }
        }

        let wantsMoreAudio = nextFrame < feedLimit
        if !receivedData, wantsMoreAudio, capture.availableFrameCount > 0,
           !renderer.isReadyForMoreMediaData {
            if let backpressureStartTime {
                if elapsedMilliseconds(since: backpressureStartTime) > OutputReconfigurationGrace.durationMilliseconds {
                    deliverFailure(RelayError.rendererFailed("the renderer stopped accepting audio"))
                    return
                }
            } else {
                backpressureStartTime = .now()
            }
        } else {
            backpressureStartTime = nil
        }

        // Ring is dry and the playhead has consumed everything queued. Park the
        // clock at the current position; the next captured audio launches a new
        // segment with the full device delay lead.
        if capture.availableFrameCount == 0, let currentPlayhead = playheadFrame(), currentPlayhead >= nextFrame {
            parkTimeline(at: max(nextFrame, currentPlayhead))
        }
    }

    private func launchTimelineIfPossible(plan: PlaybackLeadPlan) {
        guard let chunk = capture.dequeueChunk(withMaximumFrameCount: Self.maximumChunkFrames) else {
            return
        }
        let base = parkedBaseFrame
        let firstFrame = base + plan.targetLeadFrames
        do {
            try enqueue(chunk: chunk, atFrame: firstFrame)
        } catch {
            deliverFailure(error)
            return
        }

        nextFrame = firstFrame + Int64(chunk.frameCount)
        enqueuedFrameCount = Int64(chunk.frameCount)
        segmentStartFrame = base
        synchronizer.setRate(1, time: mediaTime(forFrame: base))
        timelineIsRunning = true
        lastPlayheadFrame = base
        lastPlayheadChangeTime = .now()
        backpressureStartTime = nil
    }

    private func enqueue(chunk: SRPCMChunk, atFrame frame: Int64) throws {
        let sampleBuffer = try factory.makeSampleBuffer(
            data: chunk.data,
            frameCount: chunk.frameCount,
            startingAtFrame: frame
        )
        renderer.enqueue(sampleBuffer)
    }

    private func parkTimeline(at frame: Int64) {
        let clamped = max(0, frame)
        let restartTime = mediaTime(forFrame: clamped)

        synchronizer.setRate(0, time: restartTime)
        renderer.flush()
        parkedBaseFrame = clamped
        nextFrame = clamped
        segmentStartFrame = clamped
        enqueuedFrameCount = 0
        timelineIsRunning = false
        lastPlayheadFrame = nil
        lastPlayheadChangeTime = nil
        backpressureStartTime = nil
        pauseTransitionStartTime = .now()
        pauseTransitionTargetFrame = clamped
    }

    /// Spatial Audio mode changes legitimately reconfigure the AirPods output.
    /// AVFoundation asks clients to flush and enqueue again from the current
    /// playhead; treating this notification as fatal caused the first toggle to
    /// stop the relay. Keep captured PCM in the ring, stop the clock, flush,
    /// rebase, and relaunch with the first buffer scheduled a device-delay lead
    /// ahead of the parked clock. Queueing onto a running clock after a flush
    /// can leave the renderer silent.
    private func recoverRendererAfterConfigurationChange(suggestedFlushTime: CMTime? = nil) {
        guard isStarted && !failureWasDelivered else { return }
        if !rendererRecoveryIsActive {
            lastRendererConfigurationChangeTime = .now()
        }

        // OutputConfigurationDidChange and WasFlushedAutomatically commonly
        // arrive as a pair. If the first notification is still waiting for the
        // timebase to pause, its serialized flush already covers the second.
        guard !(rendererRecoveryIsActive && pauseTransitionStartTime != nil) else { return }
        rendererRecoveryIsActive = true

        let playhead = synchronizer.currentTime()
        // Park the clock at the current playhead (or the system's flush time),
        // never at the far end of the old queued lead: the renderer has just
        // dropped that queue, and the next launch schedules fresh PCM a full
        // device-delay lead ahead of the parked clock.
        let fallback = timelineIsRunning ? (playheadFrame() ?? 0) : parkedBaseFrame
        let restartFrame = RendererRecoveryTimeline.restartFrame(
            currentTime: playhead,
            suggestedFlushTime: suggestedFlushTime,
            timescale: timeScale,
            fallbackFrame: fallback
        )
        parkTimeline(at: restartFrame)
    }

    private func installRendererObservers() {
        let center = NotificationCenter.default
        let outputToken = center.addObserver(
            forName: .AVSampleBufferAudioRendererOutputConfigurationDidChange,
            object: renderer,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.serializationQueue.async { [self] in
                self.recoverRendererAfterConfigurationChange()
            }
        }
        notificationTokens.append(outputToken)

        let flushToken = center.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer,
            queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let flushTime = (notification.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue
            self.serializationQueue.async { [self] in
                self.recoverRendererAfterConfigurationChange(suggestedFlushTime: flushTime)
            }
        }
        notificationTokens.append(flushToken)
    }

    private func removeRendererObservers() {
        let center = NotificationCenter.default
        notificationTokens.forEach(center.removeObserver)
        notificationTokens.removeAll()
    }

    /// Re-reads the pinned output device's latency. Returns true when the
    /// reported delay moved enough to require restarting the running timeline.
    private func refreshLatencyIfNeeded() -> Bool {
        let now = DispatchTime.now()
        if let last = lastLatencyRefreshTime, now.uptimeNanoseconds >= last.uptimeNanoseconds {
            let elapsed = now.uptimeNanoseconds - last.uptimeNanoseconds
            if elapsed < PlaybackLeadPolicy.latencyRefreshMilliseconds * 1_000_000 {
                return false
            }
        }
        lastLatencyRefreshTime = now
        return refreshLatencyNow()
    }

    private func refreshLatencyNow() -> Bool {
        guard let sample = OutputLatencyReader.read(deviceID: outputDeviceID) else {
            return false
        }
        let previousReported = leadPlan.reportedDelayFrames
        let newPlan = PlaybackLeadPolicy.plan(sampleRate: sampleRate, latency: sample)
        // A single failed property read must not drop a live plan back to the
        // conservative fallback floor; keep the last good measurement instead.
        if previousReported > 0, newPlan.reportedDelayFrames == 0 {
            return false
        }
        latencySample = sample
        leadPlan = newPlan
        guard timelineIsRunning else { return false }
        let threshold = sampleRate * PlaybackLeadPolicy.latencyJumpMilliseconds / 1_000
        let jump = abs(Double(newPlan.reportedDelayFrames - previousReported))
        return jump > threshold
    }

    private func playheadFrame() -> Int64? {
        let current = synchronizer.currentTime()
        guard current.isNumeric else { return nil }
        let converted = CMTimeConvertScale(current, timescale: timeScale, method: .roundTowardZero)
        guard converted.isNumeric else { return nil }
        return converted.value
    }

    private func updateClockTracking(playhead: Int64) {
        if lastPlayheadFrame != playhead {
            lastPlayheadFrame = playhead
            lastPlayheadChangeTime = .now()
        }
    }

    private func millisecondsSincePlayheadAdvance() -> UInt64 {
        guard let lastPlayheadChangeTime else { return 0 }
        return elapsedMilliseconds(since: lastPlayheadChangeTime)
    }

    private func isClockHeld() -> Bool {
        millisecondsSincePlayheadAdvance() >= PlaybackLeadPolicy.clockHoldMilliseconds
    }

    private func trimRing(to maximumFrames: Int64) {
        guard maximumFrames >= 0 else { return }
        let available = Int64(capture.availableFrameCount)
        guard available > maximumFrames else { return }
        discardFrames(available - maximumFrames)
    }

    private func discardFrames(_ count: Int64) {
        guard count > 0 else { return }
        _ = capture.discardFrames(maximumFrameCount: UInt32(clamping: count))
    }

    private func deliverFailure(_ error: Error) {
        guard !failureWasDelivered else { return }
        failureWasDelivered = true
        // Failures go directly to the coordinator queue, which owns capture
        // start/stop. Calling capture.stop() here raced its health checks and
        // teardown. The coordinator restores direct output without a UI round trip.
        onFailure(error)
    }

    private func mediaTime(forFrame frame: Int64) -> CMTime {
        CMTime(value: frame, timescale: timeScale)
    }

    private func elapsedMilliseconds(since time: DispatchTime) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let then = time.uptimeNanoseconds
        guard now >= then else { return 0 }
        return (now - then) / 1_000_000
    }

    private func performSync<T>(_ work: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return work()
        }
        return serializationQueue.sync(execute: work)
    }
}

private final class PCMSampleBufferFactory {
    private let formatDescription: CMAudioFormatDescription
    private let timescale: CMTimeScale

    init(sampleRate: Double) throws {
        let roundedRate = sampleRate.rounded()
        guard roundedRate > 0, roundedRate <= Double(Int32.max) else {
            throw RelayError.unsupportedTapFormat("invalid sample rate \(sampleRate)")
        }
        timescale = CMTimeScale(roundedRate)

        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &format,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &description
        )
        try CoreAudioFailure.check(status, operation: "Creating the stereo PCM description")
        guard let description else {
            throw RelayError.unsupportedTapFormat("Core Media rejected the PCM description")
        }
        formatDescription = description
    }

    func makeSampleBuffer(
        data: Data,
        frameCount: UInt32,
        startingAtFrame: Int64
    ) throws -> CMSampleBuffer {
        guard frameCount > 0, data.count == Int(frameCount) * 8 else {
            throw RelayError.captureFailed("an incomplete PCM chunk was received")
        }

        var blockBuffer: CMBlockBuffer?
        try CoreAudioFailure.check(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: data.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: data.count,
                flags: 0,
                blockBufferOut: &blockBuffer
            ),
            operation: "Allocating an audio block buffer"
        )
        guard let blockBuffer else {
            throw RelayError.captureFailed("Core Media did not allocate an audio buffer")
        }

        let copyStatus = data.withUnsafeBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        try CoreAudioFailure.check(copyStatus, operation: "Copying a PCM audio chunk")

        var sampleBuffer: CMSampleBuffer?
        let presentationTime = CMTime(value: startingAtFrame, timescale: timescale)
        try CoreAudioFailure.check(
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: formatDescription,
                sampleCount: CMItemCount(frameCount),
                presentationTimeStamp: presentationTime,
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            ),
            operation: "Creating a PCM sample buffer"
        )
        guard let sampleBuffer else {
            throw RelayError.captureFailed("Core Media did not create a sample buffer")
        }
        return sampleBuffer
    }
}
