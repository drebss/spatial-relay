import CoreAudio
import CoreMedia
import XCTest
@testable import SpatialRelay

final class CoreLogicTests: XCTestCase {
    private func makeProcess(
        id: AudioObjectID,
        pid: pid_t,
        bundleIdentifier: String,
        owningAppBundleIdentifier: String? = nil,
        applicationName: String,
        outputDeviceIDs: [AudioDeviceID] = [],
        isRunningOutput: Bool = false
    ) -> AudioProcessInfo {
        AudioProcessInfo(
            id: id,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            owningAppBundleIdentifier: owningAppBundleIdentifier,
            applicationName: applicationName,
            outputDeviceIDs: outputDeviceIDs,
            isRunningOutput: isRunningOutput
        )
    }

    // MARK: - Universal tap planning

    func testTapPlannerExcludesOwnProcessAndNativeSpatialProcesses() {
        let own = makeProcess(
            id: 10, pid: 501, bundleIdentifier: "com.spatializeall.app",
            applicationName: "Spatialize All", isRunningOutput: true
        )
        let music = makeProcess(
            id: 11, pid: 502, bundleIdentifier: "com.apple.Music",
            applicationName: "Music", isRunningOutput: true
        )
        let spotify = makeProcess(
            id: 12, pid: 503, bundleIdentifier: "com.spotify.client",
            applicationName: "Spotify", isRunningOutput: true
        )
        let safariGPU = makeProcess(
            id: 13, pid: 504, bundleIdentifier: "com.apple.WebKit.GPU",
            applicationName: "com.apple.WebKit.GPU"
        )
        let chromeHelper = makeProcess(
            id: 14, pid: 505, bundleIdentifier: "com.google.Chrome.helper",
            owningAppBundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome",
            outputDeviceIDs: [400],
            isRunningOutput: true
        )
        let cli = makeProcess(
            id: 15, pid: 506, bundleIdentifier: "",
            applicationName: "Some CLI tool"
        )

        let plan = RelayTapPlanner.plan(
            processes: [spotify, own, music, safariGPU, chromeHelper, cli],
            ownProcessID: own.id,
            ownPID: own.pid,
            ownBundleIdentifier: "com.spatializeall.app"
        )

        XCTAssertEqual(Set(plan.excludedProcessIDs), [own.id, music.id, safariGPU.id])
        XCTAssertEqual(Set(plan.capturableProcesses.map(\.id)), [spotify.id, chromeHelper.id, cli.id])
        XCTAssertEqual(plan.capturableProcesses.map(\.id), [spotify.id, chromeHelper.id, cli.id])
        XCTAssertEqual(plan.activeCapturableProcesses.map(\.id), [spotify.id, chromeHelper.id])

        XCTAssertTrue(plan.excludedBundleIdentifiers.contains("com.spatializeall.app"))
        XCTAssertTrue(plan.excludedBundleIdentifiers.contains("com.apple.Music"))
        XCTAssertTrue(plan.excludedBundleIdentifiers.contains("com.apple.FaceTime"))
        XCTAssertTrue(plan.excludedBundleIdentifiers.contains("com.apple.WebKit.GPU"))
        XCTAssertFalse(plan.excludedBundleIdentifiers.contains("com.spotify.client"))
        XCTAssertFalse(plan.excludedBundleIdentifiers.contains("com.google.Chrome"))
        XCTAssertEqual(
            plan.excludedBundleIdentifiers,
            RelayTapPlanner.normalizedBundleIdentifiers(plan.excludedBundleIdentifiers)
        )
    }

    func testTapPlannerStillExcludesOwnProcessByPIDWhenObjectLookupIsMissing() {
        let own = makeProcess(
            id: 10, pid: 501, bundleIdentifier: "com.spatializeall.app",
            applicationName: "Spatialize All", isRunningOutput: true
        )
        let spotify = makeProcess(
            id: 12, pid: 503, bundleIdentifier: "com.spotify.client",
            applicationName: "Spotify", isRunningOutput: true
        )

        let plan = RelayTapPlanner.plan(
            processes: [own, spotify],
            ownProcessID: nil,
            ownPID: own.pid,
            ownBundleIdentifier: "com.spatializeall.app"
        )

        XCTAssertEqual(plan.excludedProcessIDs, [own.id])
        XCTAssertEqual(plan.capturableProcesses.map(\.id), [spotify.id])
    }

    func testNativeSpatialExclusionsCoverAppsHelpersAndCallAgents() {
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 1, pid: 1, bundleIdentifier: "com.apple.Music", applicationName: "Music"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 2, pid: 2, bundleIdentifier: "com.apple.Music.Helper",
            owningAppBundleIdentifier: "com.apple.Music", applicationName: "Music"
        )))
        // A helper whose Core Audio bundle ID prefix names a native app is
        // excluded even when its owning app bundle cannot be resolved.
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 3, pid: 3, bundleIdentifier: "com.apple.Music.Helper", applicationName: "Music Helper"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 4, pid: 4, bundleIdentifier: "com.apple.Safari", applicationName: "Safari"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 5, pid: 5, bundleIdentifier: "com.apple.WebKit.GPU", applicationName: "com.apple.WebKit.GPU"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 6, pid: 6, bundleIdentifier: "com.apple.FaceTime", applicationName: "FaceTime"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 7, pid: 7, bundleIdentifier: "com.apple.avconferenced", applicationName: "avconferenced"
        )))
        XCTAssertTrue(NativeSpatialAudio.excludes(process: makeProcess(
            id: 8, pid: 8, bundleIdentifier: "com.colliderli.iina", applicationName: "IINA"
        )))

        XCTAssertFalse(NativeSpatialAudio.excludes(process: makeProcess(
            id: 9, pid: 9, bundleIdentifier: "com.spotify.client", applicationName: "Spotify"
        )))
        XCTAssertFalse(NativeSpatialAudio.excludes(process: makeProcess(
            id: 10, pid: 10, bundleIdentifier: "com.google.Chrome.helper",
            owningAppBundleIdentifier: "com.google.Chrome", applicationName: "Google Chrome"
        )))
        XCTAssertFalse(NativeSpatialAudio.excludes(process: makeProcess(
            id: 11, pid: 11, bundleIdentifier: "", applicationName: "Unknown"
        )))
    }

    func testOutermostApplicationResolvesNestedHelpersToTheOuterApp() {
        XCTAssertEqual(
            AppBundlePath.outermostApplication(
                containing: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/A/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
            ),
            "/Applications/Google Chrome.app"
        )
        XCTAssertEqual(
            AppBundlePath.outermostApplication(containing: "/Applications/Spotify.app/Contents/MacOS/Spotify"),
            "/Applications/Spotify.app"
        )
        XCTAssertNil(
            AppBundlePath.outermostApplication(
                containing: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
            )
        )
        XCTAssertNil(AppBundlePath.outermostApplication(containing: "relative/path"))
    }

    func testSharedOutputDeviceSelectionIgnoresIdleProcessesAndRejectsAmbiguity() {
        let activeA = makeProcess(
            id: 1, pid: 1, bundleIdentifier: "com.spotify.client",
            applicationName: "Spotify", outputDeviceIDs: [401], isRunningOutput: true
        )
        let activeB = makeProcess(
            id: 2, pid: 2, bundleIdentifier: "com.google.Chrome.helper",
            owningAppBundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome", outputDeviceIDs: [401], isRunningOutput: true
        )
        let idle = makeProcess(
            id: 3, pid: 3, bundleIdentifier: "org.videolan.vlc",
            applicationName: "VLC", outputDeviceIDs: [999], isRunningOutput: false
        )

        XCTAssertEqual(AudioHardwareClient.sharedOutputDeviceID(processes: [activeA, activeB, idle]), 401)
        XCTAssertEqual(
            AudioHardwareClient.sharedOutputDeviceID(processes: [activeA, idle]),
            401,
            "Idle processes with stale device lists must not make active routing ambiguous"
        )
        XCTAssertNil(AudioHardwareClient.sharedOutputDeviceID(processes: [idle]))

        let otherDeviceB = makeProcess(
            id: 4, pid: 4, bundleIdentifier: "com.tidal.desktop",
            applicationName: "TIDAL", outputDeviceIDs: [402], isRunningOutput: true
        )
        XCTAssertNil(AudioHardwareClient.sharedOutputDeviceID(processes: [activeA, otherDeviceB]))
    }

    func testPlayingProcessesMatchOnlyRunningOutputOnTheTapDevice() {
        let spotifyOnTap = makeProcess(
            id: 1, pid: 1, bundleIdentifier: "com.spotify.client",
            applicationName: "Spotify", outputDeviceIDs: [301], isRunningOutput: true
        )
        let chromeElsewhere = makeProcess(
            id: 2, pid: 2, bundleIdentifier: "com.google.Chrome.helper",
            owningAppBundleIdentifier: "com.google.Chrome",
            applicationName: "Google Chrome", outputDeviceIDs: [302], isRunningOutput: true
        )
        let idleOnTap = makeProcess(
            id: 3, pid: 3, bundleIdentifier: "org.videolan.vlc",
            applicationName: "VLC", outputDeviceIDs: [301], isRunningOutput: false
        )

        let playing = RelayTapPlanner.playingProcesses(
            throughTapDevice: 301,
            in: [spotifyOnTap, chromeElsewhere, idleOnTap]
        )
        XCTAssertEqual(playing.map(\.id), [spotifyOnTap.id])
    }

    func testUniversalTapDescriptionIsExclusiveDeviceBoundAndHonorsMuteState() {
        let output = OutputDeviceInfo(
            id: 301,
            uid: "selected-airpods-output",
            name: "AirPods Max",
            sampleRate: 48_000
        )
        let excludedIDs: [AudioObjectID] = [10, 11]
        let bundleIDs = ["com.apple.Music", "com.spatializeall.app"]

        let probe = AudioHardwareClient.tapDescription(
            excludingProcessIDs: excludedIDs,
            excludingBundleIdentifiers: bundleIDs,
            outputDevice: output,
            muted: false
        )

        XCTAssertEqual(probe.name, "Spatialize All")
        XCTAssertEqual(probe.deviceUID, output.uid)
        XCTAssertEqual(probe.stream, 0)
        XCTAssertFalse(
            probe.isMixdown,
            "Mixdown selects a different capture path that can glitch on Bluetooth output"
        )
        XCTAssertFalse(probe.isMono)
        XCTAssertEqual(probe.processes, excludedIDs)
        XCTAssertTrue(
            probe.isExclusive,
            "Every process on the device stream except this relay and native-spatial apps should be tapped"
        )
        XCTAssertTrue(probe.isPrivate)
        XCTAssertEqual(probe.muteBehavior, .unmuted)
        assertBundleExclusionsIfSupported(probe, expected: bundleIDs)

        let muted = AudioHardwareClient.tapDescription(
            excludingProcessIDs: excludedIDs,
            excludingBundleIdentifiers: bundleIDs,
            outputDevice: output,
            muted: true
        )
        XCTAssertEqual(muted.muteBehavior, .mutedWhenTapped)
        XCTAssertTrue(muted.isExclusive)
        XCTAssertEqual(muted.processes, excludedIDs)
    }

    func testAirPodsMaxUSBTapKeepsSpatialPlaybackOnDefaultOutput() {
        let usbUID = "AppleUSBAudioEngine:Apple Inc.:AirPods Max USB Audio:TEST:4"
        let output = OutputDeviceInfo(
            id: 301,
            uid: "headphones:output",
            name: "My headphones",
            sampleRate: 48_000,
            hiddenTapDevice: TapDevice(id: 777, uid: usbUID)
        )

        let tap = AudioHardwareClient.tapDescription(
            excludingProcessIDs: [12],
            excludingBundleIdentifiers: [],
            outputDevice: output,
            muted: true
        )

        XCTAssertEqual(tap.deviceUID, usbUID)
        XCTAssertEqual(output.uid, "headphones:output")
        XCTAssertTrue(output.isLikelySpatialAudioHeadphones)
        XCTAssertEqual(tap.stream, 0)
        XCTAssertFalse(tap.isMixdown)
        XCTAssertEqual(tap.processes, [12])
        XCTAssertEqual(tap.muteBehavior, .mutedWhenTapped)
        XCTAssertTrue(tap.isExclusive)
    }

    func testAirPodsOutputDetectionIsCaseInsensitive() {
        let airPods = OutputDeviceInfo(
            id: 1,
            uid: "airpods",
            name: "TEST AIRPODS PRO",
            sampleRate: 48_000
        )
        let speakers = OutputDeviceInfo(
            id: 2,
            uid: "speakers",
            name: "MacBook Pro Speakers",
            sampleRate: 48_000
        )

        XCTAssertTrue(airPods.isLikelySpatialAudioHeadphones)
        XCTAssertFalse(speakers.isLikelySpatialAudioHeadphones)
    }

    // MARK: - Capture safety and rebuild policies

    func testCaptureSafetyPolicyOnlyTimesOutWhileAudioPlaysWithoutSignal() {
        XCTAssertEqual(CaptureSafetyPolicy.probeTimeoutMilliseconds, 6_000)
        XCTAssertEqual(CaptureSafetyPolicy.mutedVerificationTimeoutMilliseconds, 6_000)

        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: false, isMuted: false, isPlayingThroughTap: true, silentForMilliseconds: 5_999
            ),
            .keepWaiting
        )
        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: false, isMuted: false, isPlayingThroughTap: true, silentForMilliseconds: 6_000
            ),
            .timedOut
        )
        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: false, isMuted: true, isPlayingThroughTap: true, silentForMilliseconds: 6_000
            ),
            .timedOut
        )
        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: true, isMuted: false, isPlayingThroughTap: true, silentForMilliseconds: 60_000
            ),
            .keepWaiting
        )
        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: false, isMuted: false, isPlayingThroughTap: false, silentForMilliseconds: 60_000
            ),
            .keepWaiting,
            "A quiet Mac with nothing playing must never be treated as a failed capture"
        )
        XCTAssertEqual(
            CaptureSafetyPolicy.action(
                hasSignal: true, isMuted: true, isPlayingThroughTap: true, silentForMilliseconds: 60_000
            ),
            .keepWaiting
        )
    }

    func testRebuildPolicyTracksExclusionsAndAlternateTapDeviceOnlyWhileAudioIsActive() {
        XCTAssertTrue(
            RelayRebuildPolicy.shouldRebuild(
                exclusionSetChanged: true, tapDeviceChanged: false, hasActiveCapturableProcess: false
            )
        )
        XCTAssertTrue(
            RelayRebuildPolicy.shouldRebuild(
                exclusionSetChanged: false, tapDeviceChanged: true, hasActiveCapturableProcess: true
            )
        )
        XCTAssertFalse(
            RelayRebuildPolicy.shouldRebuild(
                exclusionSetChanged: false, tapDeviceChanged: true, hasActiveCapturableProcess: false
            ),
            "A paused Mac should not churn the tap when routing metadata changes"
        )
        XCTAssertFalse(
            RelayRebuildPolicy.shouldRebuild(
                exclusionSetChanged: false, tapDeviceChanged: false, hasActiveCapturableProcess: true
            )
        )
    }

    func testOSStatusDescriptionShowsFourCharacterCode() {
        let status = OSStatus(bitPattern: 0x666D743F) // 'fmt?'
        XCTAssertEqual(CoreAudioFailure.describe(status), "'fmt?' / 1718449215")
        XCTAssertEqual(CoreAudioFailure.describe(-50), "-50")
    }

    // MARK: - Renderer recovery and playback policies

    func testRendererRecoveryRebasesAtLatestValidOutputTime() {
        let timescale: CMTimeScale = 48_000
        let currentTime = CMTime(value: 96_000, timescale: timescale)

        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: currentTime,
                suggestedFlushTime: CMTime(value: 72_000, timescale: timescale),
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            96_000,
            "Flushed renderer timestamps must not force the live timeline backwards"
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: currentTime,
                suggestedFlushTime: CMTime(value: 120_000, timescale: timescale),
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            120_000,
            "A later automatic-flush timestamp must remain eligible as the restart anchor"
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: .invalid,
                suggestedFlushTime: nil,
                timescale: timescale,
                fallbackFrame: 150_000
            ),
            150_000
        )
    }

    func testRendererRecoveryRoundsUpToTheNextAudioFrame() {
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: CMTime(value: 1, timescale: 1_000),
                suggestedFlushTime: nil,
                timescale: 44_100,
                fallbackFrame: 0
            ),
            45
        )
    }

    func testLeadPolicySchedulesAirPodsAtReportedDelayPlusMargin() {
        // The AirPods Pro output reports 7680 + 512 frames at 48 kHz (170.7 ms).
        let sample = OutputLatencyInfo(
            deviceLatencyFrames: 7_680,
            safetyOffsetFrames: 0,
            ioBufferFrames: 512,
            streamLatencyFrames: 0,
            deviceSampleRate: 48_000,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        let plan = PlaybackLeadPolicy.plan(sampleRate: 48_000, latency: sample)
        XCTAssertEqual(plan.reportedDelayFrames, 8_192)
        XCTAssertEqual(plan.ioBufferFrames, 512)
        XCTAssertEqual(plan.targetLeadFrames, 8_192 + 2_880, "Reported delay plus 60 ms margin")
        XCTAssertEqual(plan.lateFloorFrames, 8_192 + 1_440, "Never enqueue less than 30 ms above reported delay")
        XCTAssertEqual(plan.launchRingFrames, 512)
        XCTAssertEqual(plan.holdRingFrames, 512 + 480)
        XCTAssertEqual(plan.normalTotalFrames, plan.targetLeadFrames + 512)
        XCTAssertEqual(plan.drainTriggerFrames, plan.normalTotalFrames + 240)
    }

    func testLeadPolicyAddsBuiltInCompensationAndScalesSampleRates() {
        let builtIn = OutputLatencyInfo(
            deviceLatencyFrames: 1_064,
            safetyOffsetFrames: 0,
            ioBufferFrames: 512,
            streamLatencyFrames: 0,
            deviceSampleRate: 48_000,
            transportType: kAudioDeviceTransportTypeBuiltIn
        )
        let plan = PlaybackLeadPolicy.plan(sampleRate: 48_000, latency: builtIn)
        XCTAssertEqual(plan.reportedDelayFrames, 1_576)
        XCTAssertEqual(plan.targetLeadFrames, 1_576 + 2_400 + 2_880, "Built-in output needs extra headroom")

        let scaled = PlaybackLeadPolicy.plan(sampleRate: 44_100, latency: builtIn)
        XCTAssertEqual(scaled.reportedDelayFrames, Int64((Double(1_576) * 44_100 / 48_000).rounded()))
        XCTAssertEqual(scaled.ioBufferFrames, 470)
        XCTAssertEqual(scaled.targetLeadFrames, 1_448 + 2_205 + 2_646)
        XCTAssertEqual(scaled.lateFloorFrames, 1_448 + 2_205 + 1_323)
    }

    func testLeadPolicyFallsBackToTransportFloorsWhenLatencyIsUnavailable() {
        let unknown = PlaybackLeadPolicy.plan(sampleRate: 48_000, latency: nil)
        XCTAssertEqual(unknown.reportedDelayFrames, 0)
        XCTAssertEqual(unknown.ioBufferFrames, 480)
        XCTAssertEqual(unknown.targetLeadFrames, 24_000, "Unknown wireless routes keep the 500 ms floor")
        XCTAssertEqual(unknown.lateFloorFrames, 22_560)
        XCTAssertEqual(unknown.normalTotalFrames, 24_480)

        let wiredWithoutBuffer = OutputLatencyInfo(
            deviceLatencyFrames: 200,
            safetyOffsetFrames: 40,
            ioBufferFrames: 0,
            streamLatencyFrames: 0,
            deviceSampleRate: 48_000,
            transportType: kAudioDeviceTransportTypeUSB
        )
        let wired = PlaybackLeadPolicy.plan(sampleRate: 48_000, latency: wiredWithoutBuffer)
        XCTAssertEqual(wired.reportedDelayFrames, 0)
        XCTAssertEqual(wired.targetLeadFrames, 12_000, "Wired fallback is 250 ms")
        XCTAssertEqual(wired.ioBufferFrames, 480)
    }

    func testRecoveryRecognizesPlaybackWithTwoHundredMillisecondsStillQueued() {
        let playhead = CMTime(value: 1_001, timescale: 48_000)
        XCTAssertEqual(
            RendererRecoveryTimeline.bufferedFrameCount(
                currentTime: playhead,
                segmentStartFrame: 1_000,
                nextFrame: 10_601,
                timescale: 48_000
            ),
            9_600,
            "Renderer queue lead must not be confused with a stopped output clock"
        )
        XCTAssertTrue(
            RendererRecoveryTimeline.hasPlaybackProgress(
                currentTime: playhead,
                rate: 1,
                segmentStartFrame: 1_000,
                timescale: 48_000
            )
        )
    }

    func testRecoveryRecognizesShortBurstBeforeFortyMillisecondsHavePlayed() {
        for playedFrames: Int64 in [1, 128, 512, 1_919] {
            XCTAssertTrue(
                RendererRecoveryTimeline.hasPlaybackProgress(
                    currentTime: CMTime(value: 1_000 + playedFrames, timescale: 48_000),
                    rate: 1,
                    segmentStartFrame: 1_000,
                    timescale: 48_000
                ),
                "Even a short rendered burst confirms that the output has resumed"
            )
        }
    }

    func testRecoveryRequiresAdvancingValidTimeAndRunningClock() {
        func hasProgress(at time: CMTime, rate: Double = 1, timescale: CMTimeScale = 48_000) -> Bool {
            RendererRecoveryTimeline.hasPlaybackProgress(
                currentTime: time,
                rate: rate,
                segmentStartFrame: 1_000,
                timescale: timescale
            )
        }

        XCTAssertFalse(hasProgress(at: CMTime(value: 1_000, timescale: 48_000)))
        XCTAssertFalse(hasProgress(at: CMTime(value: 999, timescale: 48_000)))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), rate: 0))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), rate: .nan))
        XCTAssertFalse(hasProgress(at: CMTime(value: 1_001, timescale: 48_000), timescale: 0))
        for time in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            XCTAssertFalse(hasProgress(at: time))
        }
    }

    func testPauseConfirmationRequiresBothStoppedRateAndRequestedTime() {
        XCTAssertTrue(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 100, timescale: 48_000),
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 99, timescale: 48_000),
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: CMTime(value: 100, timescale: 48_000),
                rate: 1,
                targetFrame: 100,
                timescale: 48_000
            )
        )
        XCTAssertFalse(
            RendererRecoveryTimeline.isPaused(
                currentTime: .invalid,
                rate: 0,
                targetFrame: 100,
                timescale: 48_000
            )
        )
    }

    func testPlaybackBufferIncludesPendingRendererFramesAndClampsPlayhead() {
        func buffered(at time: CMTime) -> Int64 {
            RendererRecoveryTimeline.bufferedFrameCount(
                currentTime: time,
                segmentStartFrame: 1_000,
                nextFrame: 3_000,
                timescale: 48_000
            )
        }

        XCTAssertEqual(buffered(at: CMTime(value: 1_500, timescale: 48_000)), 1_500)
        XCTAssertEqual(buffered(at: CMTime(value: 4_000, timescale: 48_000)), 0)
        XCTAssertEqual(buffered(at: CMTime(value: 500, timescale: 48_000)), 2_000)
        XCTAssertEqual(buffered(at: .invalid), 2_000)
    }

    func testRendererRecoveryRejectsNonNumericAndNegativeAnchors() {
        for currentTime in [CMTime.invalid, .indefinite, .positiveInfinity, .negativeInfinity] {
            XCTAssertEqual(
                RendererRecoveryTimeline.restartFrame(
                    currentTime: currentTime,
                    suggestedFlushTime: .indefinite,
                    timescale: 48_000,
                    fallbackFrame: 123
                ),
                123
            )
        }
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: CMTime(value: -100, timescale: 48_000),
                suggestedFlushTime: nil,
                timescale: 48_000,
                fallbackFrame: 123
            ),
            0
        )
        XCTAssertEqual(
            RendererRecoveryTimeline.restartFrame(
                currentTime: .zero,
                suggestedFlushTime: nil,
                timescale: 0,
                fallbackFrame: -100
            ),
            0
        )
    }

    func testOutputReconfigurationGraceIncludesFiveSecondBoundary() {
        let start: UInt64 = 10_000
        XCTAssertTrue(
            OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: start,
                nowUptimeNanoseconds: start + OutputReconfigurationGrace.durationNanoseconds
            )
        )
        XCTAssertFalse(
            OutputReconfigurationGrace.contains(
                startUptimeNanoseconds: start,
                nowUptimeNanoseconds: start + OutputReconfigurationGrace.durationNanoseconds + 1
            )
        )
    }

    // MARK: - Capture bridge

    func testCaptureRingPreservesStereoFramesAndConsumesPeak() throws {
        let bridge = SRAudioCaptureBridge()
        let input: [Float] = [0.25, -0.5, 0.75, -0.125, -0.2, 0.4]
        let data = input.withUnsafeBytes { Data($0) }

        bridge.debugEnqueueInterleavedFloat(data)

        XCTAssertEqual(bridge.availableFrameCount, 3)
        XCTAssertEqual(bridge.capturedFrameCount, 3)
        XCTAssertEqual(bridge.peakLevel, 0.75, accuracy: 0.0001)
        XCTAssertEqual(bridge.peakLevel, 0, accuracy: 0.0001)

        let firstChunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 2))
        XCTAssertEqual(firstChunk.frameCount, 2)
        XCTAssertEqual(floatArray(from: firstChunk.data), Array(input.prefix(4)))

        let secondChunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 8))
        XCTAssertEqual(secondChunk.frameCount, 1)
        XCTAssertEqual(floatArray(from: secondChunk.data), Array(input.suffix(2)))
        XCTAssertEqual(bridge.availableFrameCount, 0)
    }

    func testCaptureRingIgnoresPartialStereoFramesAndZeroLengthReads() throws {
        let bridge = SRAudioCaptureBridge()
        bridge.debugEnqueueInterleavedFloat(Data())
        bridge.debugEnqueueInterleavedFloat([Float(0.8)].withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 0)
        XCTAssertNil(bridge.dequeueChunk(withMaximumFrameCount: 1))

        let input: [Float] = [0.25, -0.5, 0.75]
        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 0)
        bridge.debugEnqueueInterleavedFloat(Array(input.prefix(2)).withUnsafeBytes { Data($0) })
        XCTAssertEqual(bridge.availableFrameCount, 1)
        XCTAssertNil(bridge.dequeueChunk(withMaximumFrameCount: 0))
        XCTAssertEqual(bridge.availableFrameCount, 1)
        let chunk = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 1))
        XCTAssertEqual(floatArray(from: chunk.data), [0.25, -0.5])
    }

    func testCapturePeakRetainsLoudestCallbackUntilRead() {
        let bridge = SRAudioCaptureBridge()
        bridge.debugEnqueueInterleavedFloat([Float(0.9), -0.7].withUnsafeBytes { Data($0) })
        bridge.debugEnqueueInterleavedFloat([Float(0.1), -0.05].withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.peakLevel, 0.9, accuracy: 0.0001)
        XCTAssertEqual(bridge.peakLevel, 0, accuracy: 0.0001)
    }

    func testCaptureBridgeTracksWhetherAnyNonzeroSampleArrived() {
        let bridge = SRAudioCaptureBridge()
        XCTAssertFalse(bridge.hasReceivedSignal, "A fresh tap has not proven capture yet")

        bridge.debugEnqueueInterleavedFloat([Float(0), -0.0].withUnsafeBytes { Data($0) })
        XCTAssertFalse(bridge.hasReceivedSignal, "Silence must not count as proof of capture")

        bridge.debugEnqueueInterleavedFloat([Float(0.25), 0].withUnsafeBytes { Data($0) })
        XCTAssertTrue(bridge.hasReceivedSignal)

        bridge.reset()
        XCTAssertFalse(bridge.hasReceivedSignal)
    }

    func testCaptureDiscardKeepsNewestFramesWithoutReportingOverflow() throws {
        let bridge = SRAudioCaptureBridge()
        let input: [Float] = [1, -1, 2, -2, 3, -3, 4, -4]
        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: 0), 0)
        XCTAssertEqual(bridge.availableFrameCount, 4)
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: 2), 2)
        XCTAssertEqual(bridge.availableFrameCount, 2)
        let tail = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 1))
        XCTAssertEqual(floatArray(from: tail.data), [3, -3])
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: UInt32.max), 1)
        XCTAssertEqual(bridge.discardFrames(maximumFrameCount: UInt32.max), 0)
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 4)
        XCTAssertEqual(bridge.droppedFrameCount, 0)
    }

    func testCaptureRingBoundsOverflowAndReportsDroppedFrames() {
        let bridge = SRAudioCaptureBridge()
        let capacity = 524_288
        let extraFrames = 17
        let input = [Float](repeating: 0.1, count: (capacity + extraFrames) * 2)

        bridge.debugEnqueueInterleavedFloat(input.withUnsafeBytes { Data($0) })

        XCTAssertEqual(bridge.availableFrameCount, UInt32(capacity))
        XCTAssertEqual(bridge.capturedFrameCount, UInt64(capacity))
        XCTAssertEqual(bridge.droppedFrameCount, UInt64(extraFrames))

        bridge.reset()
        XCTAssertEqual(bridge.availableFrameCount, 0)
        XCTAssertEqual(bridge.capturedFrameCount, 0)
        XCTAssertEqual(bridge.droppedFrameCount, 0)
    }

    func testCaptureRingPreservesOrderAcrossStorageWrap() throws {
        let bridge = SRAudioCaptureBridge()
        let capacity = 524_288
        let initialFrameCount = capacity - 2
        var initial = [Float]()
        initial.reserveCapacity(initialFrameCount * 2)
        for frame in 0..<initialFrameCount {
            initial.append(Float(frame))
            initial.append(-Float(frame))
        }
        bridge.debugEnqueueInterleavedFloat(initial.withUnsafeBytes { Data($0) })

        _ = try XCTUnwrap(
            bridge.dequeueChunk(withMaximumFrameCount: UInt32(initialFrameCount - 2))
        )

        let wrapped: [Float] = [
            1_000_001, -1_000_001,
            1_000_002, -1_000_002,
            1_000_003, -1_000_003,
            1_000_004, -1_000_004,
            1_000_005, -1_000_005,
            1_000_006, -1_000_006
        ]
        bridge.debugEnqueueInterleavedFloat(wrapped.withUnsafeBytes { Data($0) })

        let output = try XCTUnwrap(bridge.dequeueChunk(withMaximumFrameCount: 8))
        let expected = Array(initial.suffix(4)) + wrapped
        XCTAssertEqual(output.frameCount, 8)
        XCTAssertEqual(floatArray(from: output.data), expected)
    }

    // MARK: - App identity

    func testApplicationBundleContainsStablePrivacyIdentity() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.spatializeall.app")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "Spatialize All")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String, "Spatialize All")
        let usageDescription = Bundle.main.object(forInfoDictionaryKey: "NSAudioCaptureUsageDescription") as? String
        XCTAssertNotNil(usageDescription)
        XCTAssertTrue(usageDescription?.contains("Spatialize All") == true)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundlePackageType") as? String, "APPL")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String, "AppIcon")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSUIElement") as? Bool, true)
    }

    private func assertBundleExclusionsIfSupported(
        _ description: CATapDescription,
        expected: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let setter = NSSelectorFromString("setBundleIDs:")
        guard description.responds(to: setter) else {
            // Before macOS 26 there are no bundle-ID exclusions; the planner
            // excludes running native-spatial processes by object ID and the
            // coordinator rebuilds when that set changes.
            return
        }
        let applied = description.value(forKey: "bundleIDs") as? [String] ?? []
        XCTAssertEqual(Set(applied), Set(expected), file: file, line: line)
        XCTAssertEqual(
            description.value(forKey: "processRestoreEnabled") as? Bool,
            true,
            "Excluded apps must stay excluded when they launch or relaunch later",
            file: file,
            line: line
        )
    }

    private func floatArray(from data: Data) -> [Float] {
        data.withUnsafeBytes { bytes in
            Array(bytes.bindMemory(to: Float.self))
        }
    }
}

final class RelayViewModelTests: XCTestCase {
    @MainActor
    func testDiscoveryKeepsMainActorResponsiveAndStartsWithoutAppsPlaying() async throws {
        let controller = FakeRelayController()
        let gate = RelayOperationGate()
        controller.discoveryGate = gate
        defer { gate.release() }
        let viewModel = RelayViewModel(coordinator: controller)

        let refreshStart = DispatchTime.now().uptimeNanoseconds
        viewModel.refresh()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - refreshStart, 250_000_000)
        try await waitUntil { controller.discoveryCount == 1 }
        viewModel.refresh()
        XCTAssertEqual(controller.discoveryCount, 1)
        XCTAssertFalse(viewModel.canToggleRelay)

        gate.release()
        try await waitUntil { viewModel.canToggleRelay }
        XCTAssertEqual(viewModel.appsState, .ready)
        XCTAssertEqual(viewModel.appsDetail, "Any app without built-in Spatial Audio")
        XCTAssertEqual(viewModel.outputState, .ready)
        XCTAssertEqual(viewModel.outputDetail, "AirPods Pro")
        XCTAssertNil(viewModel.message)
    }

    @MainActor
    func testAppsSummaryListsPlayingCapturableAppsOncePerApp() async throws {
        let controller = FakeRelayController()
        controller.discovery = RelayDiscovery(
            capturableProcesses: [
                makeProcess(
                    id: 1, pid: 11, bundleIdentifier: "com.spotify.client",
                    applicationName: "Spotify", isRunningOutput: true
                ),
                makeProcess(
                    id: 2, pid: 12, bundleIdentifier: "com.spotify.client.helper",
                    applicationName: "Spotify", isRunningOutput: true
                ),
                makeProcess(
                    id: 3, pid: 13, bundleIdentifier: "com.google.Chrome.helper",
                    owningAppBundleIdentifier: "com.google.Chrome",
                    applicationName: "Google Chrome", isRunningOutput: true
                ),
                makeProcess(
                    id: 4, pid: 14, bundleIdentifier: "org.videolan.vlc",
                    applicationName: "VLC", isRunningOutput: false
                )
            ],
            outputDevice: OutputDeviceInfo(id: 20, uid: "test-airpods", name: "AirPods Pro", sampleRate: 48_000)
        )
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay && !viewModel.isRefreshing }

        XCTAssertEqual(viewModel.appsDetail, "Spotify, Google Chrome")
        XCTAssertEqual(viewModel.appsState, .ready)
    }

    @MainActor
    func testStartIsUnavailableWithoutAnOutputDevice() async throws {
        let controller = FakeRelayController()
        controller.discovery = RelayDiscovery(capturableProcesses: [], outputDevice: nil)
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { !viewModel.isRefreshing && viewModel.outputState == .unavailable }

        XCTAssertFalse(viewModel.canToggleRelay)
        XCTAssertEqual(viewModel.outputDetail, "No default output device")
        XCTAssertEqual(viewModel.message?.kind, .warning)
    }

    @MainActor
    func testRepeatedTogglesDoNotDuplicateBlockedStartOrStop() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }

        let startGate = RelayOperationGate()
        controller.startGate = startGate
        defer { startGate.release() }
        let startTime = DispatchTime.now().uptimeNanoseconds
        viewModel.toggleRelay()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - startTime, 250_000_000)
        try await waitUntil { controller.startCount == 1 }
        viewModel.toggleRelay()
        XCTAssertTrue(viewModel.isBusy)
        XCTAssertFalse(viewModel.isRelaying)

        startGate.release()
        try await waitUntil { viewModel.isRelaying && !viewModel.isBusy }
        XCTAssertEqual(controller.startCount, 1)

        let stopGate = RelayOperationGate()
        controller.stopGate = stopGate
        defer { stopGate.release() }
        let stopTime = DispatchTime.now().uptimeNanoseconds
        viewModel.toggleRelay()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - stopTime, 250_000_000)
        try await waitUntil { controller.stopCount == 1 }
        viewModel.toggleRelay()
        XCTAssertTrue(viewModel.isBusy)

        stopGate.release()
        try await waitUntil { !viewModel.isRelaying && !viewModel.isBusy }
        XCTAssertEqual(controller.stopCount, 1)
    }

    @MainActor
    func testFailureFromStoppedSessionCannotStopRestartedRelay() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }
        let firstFailure = try XCTUnwrap(controller.failureHandler(at: 0))

        viewModel.toggleRelay()
        try await waitUntil { !viewModel.isRelaying && viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying && controller.startCount == 2 }

        firstFailure(FakeRelayFailure.pipeline)
        // Let the callback's main-actor task run before inspecting the new session.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(viewModel.isRelaying)
        XCTAssertNotEqual(viewModel.message?.kind, .error)

        let currentFailure = try XCTUnwrap(controller.failureHandler(at: 1))
        currentFailure(FakeRelayFailure.pipeline)
        try await waitUntil { !viewModel.isRelaying && viewModel.message?.kind == .error }
        try await waitUntil { !viewModel.isRefreshing }
        let failureMessage = viewModel.message
        viewModel.refresh(preservingError: true)
        try await waitUntil { !viewModel.isRefreshing }
        XCTAssertEqual(viewModel.message, failureMessage)
        viewModel.refresh()
        try await waitUntil { !viewModel.isRefreshing }
        #if arch(arm64)
        XCTAssertNil(viewModel.message)
        #else
        XCTAssertEqual(
            viewModel.message,
            RelayViewModel.Message(kind: .error, text: RelayError.unsupportedMac.localizedDescription),
            "Refreshing clears the pipeline error but preserves the Intel compatibility warning"
        )
        #endif
    }

    @MainActor
    func testRuntimeCaptureFailureIncludesRecordingPermissionHint() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }
        viewModel.toggleRelay()
        try await waitUntil { viewModel.isRelaying }

        let failure = try XCTUnwrap(controller.failureHandler(at: 0))
        failure(RelayError.audioCaptureNotReceiving)
        try await waitUntil { !viewModel.isRelaying && viewModel.message?.kind == .error }
        XCTAssertTrue(
            viewModel.message?.text.contains("Screen & System Audio Recording") == true,
            "A capture failure at runtime must tell the user where to restore permission"
        )
        try await waitUntil { !viewModel.isRefreshing }
    }

    @MainActor
    func testTerminationDuringStartupWaitsForCleanupAndIgnoresLateStart() async throws {
        let controller = FakeRelayController()
        let viewModel = RelayViewModel(coordinator: controller)
        viewModel.refresh()
        try await waitUntil { viewModel.canToggleRelay }

        let gate = RelayOperationGate()
        controller.startGate = gate
        defer { gate.release() }
        viewModel.toggleRelay()
        try await waitUntil { controller.startCount == 1 }
        var completions = 0
        viewModel.prepareForTermination { completions += 1 }
        viewModel.prepareForTermination { completions += 1 }
        XCTAssertFalse(viewModel.isReadyToTerminate)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(controller.stopCount, 0)

        gate.release()
        try await waitUntil { completions == 2 }
        XCTAssertTrue(viewModel.isReadyToTerminate)
        XCTAssertFalse(viewModel.isRelaying)
        XCTAssertFalse(viewModel.isBusy)
        XCTAssertEqual(controller.stopCount, 1)
        XCTAssertEqual(controller.events, ["start", "started", "stop"])
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !condition() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                XCTFail("Timed out waiting for relay state", file: file, line: line)
                throw FakeRelayFailure.timeout
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

private enum FakeRelayFailure: LocalizedError {
    case pipeline
    case timeout

    var errorDescription: String? { "Test relay failure" }
}

private final class RelayOperationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isReleased = false

    func wait() {
        condition.lock()
        let deadline = Date().addingTimeInterval(2)
        while !isReleased, condition.wait(until: deadline) {}
        condition.unlock()
    }

    func release() {
        condition.lock()
        isReleased = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class FakeRelayController: AudioRelayControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var storedDiscoveryCount = 0
    private var storedStartCount = 0
    private var storedStopCount = 0
    private var storedEvents: [String] = []
    private var storedDiscovery = FakeRelayController.defaultDiscovery
    private var failureHandlers: [@Sendable (Error) -> Void] = []
    // Gates are set before their operation is submitted to the serial worker queue.
    var discoveryGate: RelayOperationGate?
    var startGate: RelayOperationGate?
    var stopGate: RelayOperationGate?

    var discoveryCount: Int { lock.withLock { storedDiscoveryCount } }
    var startCount: Int { lock.withLock { storedStartCount } }
    var stopCount: Int { lock.withLock { storedStopCount } }
    var events: [String] { lock.withLock { storedEvents } }

    var discovery: RelayDiscovery {
        get { lock.withLock { storedDiscovery } }
        set { lock.withLock { storedDiscovery = newValue } }
    }

    func discover() throws -> RelayDiscovery {
        lock.withLock { storedDiscoveryCount += 1 }
        discoveryGate?.wait()
        return discovery
    }

    func start(onFailure: @escaping @Sendable (Error) -> Void) throws -> RelayDiscovery {
        lock.withLock {
            storedStartCount += 1
            failureHandlers.append(onFailure)
            storedEvents.append("start")
        }
        startGate?.wait()
        lock.withLock { storedEvents.append("started") }
        return discovery
    }

    func stop() -> Error? {
        lock.withLock {
            storedStopCount += 1
            storedEvents.append("stop")
        }
        stopGate?.wait()
        return nil
    }

    func metrics() -> RelayMetrics {
        RelayMetrics(
            peakLevel: 0,
            bufferedMilliseconds: 40,
            droppedFrameCount: 0,
            isRelayingAudio: true
        )
    }

    func healthFailure() -> Error? { nil }

    func failureHandler(at index: Int) -> (@Sendable (Error) -> Void)? {
        lock.withLock { index < failureHandlers.count ? failureHandlers[index] : nil }
    }

    private static let defaultDiscovery = RelayDiscovery(
        capturableProcesses: [],
        outputDevice: OutputDeviceInfo(id: 20, uid: "test-airpods", name: "AirPods Pro", sampleRate: 48_000)
    )
}

private func makeProcess(
    id: AudioObjectID,
    pid: pid_t,
    bundleIdentifier: String,
    owningAppBundleIdentifier: String? = nil,
    applicationName: String,
    outputDeviceIDs: [AudioDeviceID] = [],
    isRunningOutput: Bool = false
) -> AudioProcessInfo {
    AudioProcessInfo(
        id: id,
        pid: pid,
        bundleIdentifier: bundleIdentifier,
        owningAppBundleIdentifier: owningAppBundleIdentifier,
        applicationName: applicationName,
        outputDeviceIDs: outputDeviceIDs,
        isRunningOutput: isRunningOutput
    )
}
