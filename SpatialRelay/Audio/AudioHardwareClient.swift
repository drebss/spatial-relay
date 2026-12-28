import AppKit
import CoreAudio
import Darwin
import Foundation

struct AudioProcessInfo: Equatable, Identifiable, Sendable {
    let id: AudioObjectID
    let pid: pid_t
    /// The bundle identifier Core Audio reports for this process. For helpers
    /// this is the helper's own identifier.
    let bundleIdentifier: String
    /// The outermost `.app` bundle that owns the process, when one can be
    /// resolved. Browsers and Electron apps play audio from helpers inside
    /// their application bundle.
    let owningAppBundleIdentifier: String?
    /// A human-readable name: the owning app for helpers, otherwise the
    /// running process or bundle name.
    let applicationName: String
    let outputDeviceIDs: [AudioDeviceID]
    let isRunningOutput: Bool
}

struct TapDevice: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
}

/// The output device's reported playback pipeline delay. This excludes any
/// extra time the system renderer needs while priming or reconfiguring.
struct OutputLatencyInfo: Equatable, Sendable {
    let deviceLatencyFrames: UInt32
    let safetyOffsetFrames: UInt32
    let ioBufferFrames: UInt32
    let streamLatencyFrames: UInt32
    let deviceSampleRate: Double
    let transportType: UInt32
}

enum OutputLatencyReader {
    /// Reads the latency properties of a pinned output device. Returns nil
    /// when the device cannot be queried so callers can fall back safely.
    static func read(deviceID: AudioDeviceID) -> OutputLatencyInfo? {
        guard deviceID != kAudioObjectUnknown,
              let sampleRate: Double = readValue(
                  deviceID,
                  selector: kAudioDevicePropertyNominalSampleRate,
                  scope: kAudioObjectPropertyScopeGlobal
              ),
              sampleRate.isFinite,
              sampleRate > 0 else {
            return nil
        }

        let latency: UInt32 = readValue(
            deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0
        let safety: UInt32 = readValue(
            deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioObjectPropertyScopeOutput
        ) ?? 0
        let buffer: UInt32 = readValue(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        let transport: UInt32 = readValue(
            deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0

        return OutputLatencyInfo(
            deviceLatencyFrames: latency,
            safetyOffsetFrames: safety,
            ioBufferFrames: buffer,
            streamLatencyFrames: outputStreamLatency(deviceID),
            deviceSampleRate: sampleRate,
            transportType: transport
        )
    }

    private static func outputStreamLatency(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            return 0
        }
        let stride = MemoryLayout<AudioStreamID>.size
        let count = Int(size) / stride
        var streams = [AudioStreamID](repeating: kAudioObjectUnknown, count: count)
        let status = streams.withUnsafeMutableBytes { bytes in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard status == noErr,
              let first = streams.first,
              first != kAudioObjectUnknown else {
            return 0
        }
        let streamLatency: UInt32 = readValue(
            first,
            selector: kAudioStreamPropertyLatency,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        return streamLatency
    }

    private static func readValue<T>(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { value.deallocate() }
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, value)
        guard status == noErr, Int(size) == MemoryLayout<T>.size else { return nil }
        return value.pointee
    }
}

struct OutputDeviceInfo: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let sampleRate: Double
    /// macOS can route some apps to a hidden USB device while keeping the
    /// spatial renderer on the Bluetooth output identity (AirPods Max over
    /// USB-C). When present, capture this device but render to `uid`.
    var hiddenTapDevice: TapDevice?

    var tapDeviceID: AudioDeviceID { hiddenTapDevice?.id ?? id }
    var tapDeviceUID: String { hiddenTapDevice?.uid ?? uid }

    var isLikelySpatialAudioHeadphones: Bool {
        if hiddenTapDevice != nil { return true }
        let normalized = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return normalized.contains("airpods") ||
            normalized.contains("beats fit pro") ||
            normalized.contains("beats studio pro")
    }
}

enum AppBundlePath {
    /// The outermost `.app` bundle containing `path`, so a helper inside
    /// `Google Chrome.app/Contents/Frameworks/...` resolves to Google Chrome.
    static func outermostApplication(containing path: String) -> String? {
        var components: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            components.append(String(component))
            if component.lowercased().hasSuffix(".app") {
                let joined = components.joined(separator: "/")
                return joined.isEmpty ? nil : joined
            }
        }
        return nil
    }
}

/// Apps and system processes that already hand macOS spatializable audio.
/// They must keep playing directly: relaying them would spatialize their
/// output a second time and would break multichannel or native Spatial Audio.
enum NativeSpatialAudio {
    static let appBundleIdentifiers: Set<String> = [
        "com.apple.Music",
        "com.apple.TV",
        "com.apple.podcasts",
        "com.apple.QuickTimePlayerX",
        "com.apple.Safari",
        "com.apple.FaceTime",
        "com.kagi.kagimacOS",
        "com.colliderli.iina",
        "com.firecore.infuse",
        "org.Petrichor"
    ]

    /// Processes that play for a native-spatial app but do not resolve through
    /// an owning app bundle, or that are call agents whose audio macOS already
    /// handles and whose echo cancellation depends on its own timing.
    static let processBundleIdentifiers: Set<String> = [
        "com.apple.WebKit.GPU",
        "com.apple.avconferenced"
    ]

    private static let nativeAppKeys = Set(appBundleIdentifiers.map { $0.lowercased() })
    private static let nativeProcessKeys = Set(processBundleIdentifiers.map { $0.lowercased() })

    /// Every bundle identifier worth excluding at the tap level on systems
    /// that support bundle-ID exclusions.
    static let allExcludedBundleIdentifiers: [String] = {
        var seen = Set<String>()
        return (Array(appBundleIdentifiers) + Array(processBundleIdentifiers))
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.lowercased() < $1.lowercased() }
    }()

    static func isNativeApp(_ bundleIdentifier: String) -> Bool {
        nativeAppKeys.contains(bundleIdentifier.lowercased())
    }

    static func excludes(process: AudioProcessInfo) -> Bool {
        if let owner = process.owningAppBundleIdentifier?.lowercased(),
           nativeAppKeys.contains(owner) {
            return true
        }

        let bundle = process.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !bundle.isEmpty else { return false }
        if nativeProcessKeys.contains(bundle) || nativeAppKeys.contains(bundle) { return true }
        // Helpers that share their app's bundle identifier prefix.
        return nativeAppKeys.contains { bundle.hasPrefix($0 + ".") }
    }
}

struct RelayTapPlan: Equatable, Sendable {
    let excludedProcessIDs: [AudioObjectID]
    let excludedBundleIdentifiers: [String]
    let capturableProcesses: [AudioProcessInfo]

    var activeCapturableProcesses: [AudioProcessInfo] {
        capturableProcesses.filter(\.isRunningOutput)
    }
}

enum RelayTapPlanner {
    /// Decides what the universal tap captures.
    ///
    /// The tap is exclusive: it captures every process output except
    /// `excludedProcessIDs`. This relay's own process is always excluded so its
    /// rendered audio cannot be captured again, and apps that already produce
    /// native Spatial Audio stay out of the tap.
    static func plan(
        processes: [AudioProcessInfo],
        ownProcessID: AudioObjectID?,
        ownPID: pid_t = getpid(),
        ownBundleIdentifier: String?
    ) -> RelayTapPlan {
        var excludedIDs = Set<AudioObjectID>()
        var capturable: [AudioProcessInfo] = []

        for process in processes {
            let isOwnProcess = process.pid == ownPID ||
                (ownProcessID.map { $0 != kAudioObjectUnknown && process.id == $0 } ?? false)
            if isOwnProcess || NativeSpatialAudio.excludes(process: process) {
                excludedIDs.insert(process.id)
            } else {
                capturable.append(process)
            }
        }
        if let ownProcessID, ownProcessID != kAudioObjectUnknown {
            excludedIDs.insert(ownProcessID)
        }

        var bundleIDs = NativeSpatialAudio.allExcludedBundleIdentifiers
        if let ownBundleIdentifier, !ownBundleIdentifier.isEmpty {
            bundleIDs.append(ownBundleIdentifier)
        }

        let sortedCapturable = capturable.sorted { lhs, rhs in
            if lhs.isRunningOutput != rhs.isRunningOutput {
                return lhs.isRunningOutput && !rhs.isRunningOutput
            }
            return lhs.pid < rhs.pid
        }

        return RelayTapPlan(
            excludedProcessIDs: excludedIDs.sorted(),
            excludedBundleIdentifiers: normalizedBundleIdentifiers(bundleIDs),
            capturableProcesses: sortedCapturable
        )
    }

    /// Processes whose output should be arriving at a tap bound to
    /// `tapDeviceID`. Other apps may hold an output stream open to a different
    /// device, which is not evidence that this tap should be delivering audio.
    static func playingProcesses(
        throughTapDevice tapDeviceID: AudioDeviceID,
        in processes: [AudioProcessInfo]
    ) -> [AudioProcessInfo] {
        processes.filter { $0.isRunningOutput && $0.outputDeviceIDs.contains(tapDeviceID) }
    }

    static func normalizedBundleIdentifiers(_ identifiers: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []
        for identifier in identifiers {
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                normalized.append(trimmed)
            }
        }
        return normalized.sorted { $0.lowercased() < $1.lowercased() }
    }
}

final class AudioHardwareClient {
    private let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static var ownBundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "com.spatializeall.app"
    }

    /// Every process Core Audio knows about, including this app. The planner
    /// excludes this app from the tap.
    func audioProcesses() throws -> [AudioProcessInfo] {
        let objectIDs = try readObjectIDs(
            systemObject,
            address: propertyAddress(kAudioHardwarePropertyProcessObjectList),
            operation: "Reading the audio process list"
        )

        let runningApps = NSWorkspace.shared.runningApplications
        var appsByBundlePath: [String: NSRunningApplication] = [:]
        for app in runningApps {
            if let path = app.bundleURL?.standardizedFileURL.path {
                appsByBundlePath[path] = app
            }
        }
        var ownerCache: [String: (bundleIdentifier: String?, name: String?)] = [:]

        return objectIDs.compactMap { objectID in
            guard objectID != kAudioObjectUnknown else { return nil }

            let pid = (try? readPID(objectID)) ?? 0
            let coreAudioBundleID = ((try? readString(objectID, selector: kAudioProcessPropertyBundleID)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let application = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
            let applicationBundleID = application?.bundleIdentifier ?? ""
            let bundleID = coreAudioBundleID.isEmpty ? applicationBundleID : coreAudioBundleID

            let executablePath = application?.executableURL?.standardizedFileURL.path
                ?? Self.executablePath(of: pid)
            let ownerPath = executablePath.flatMap(AppBundlePath.outermostApplication(containing:))

            var ownerBundleID: String?
            var ownerName: String?
            if let ownerPath {
                if let cached = ownerCache[ownerPath] {
                    ownerBundleID = cached.bundleIdentifier
                    ownerName = cached.name
                } else {
                    let bundle = Bundle(path: ownerPath)
                    let resolvedBundleID = appsByBundlePath[ownerPath]?.bundleIdentifier
                        ?? bundle?.bundleIdentifier
                    let runningName = appsByBundlePath[ownerPath]?.localizedName
                    let diskNameRaw = FileManager.default.displayName(atPath: ownerPath)
                    let diskName = diskNameRaw.lowercased().hasSuffix(".app")
                        ? String(diskNameRaw.dropLast(4)) : diskNameRaw
                    let resolvedName = [runningName, diskName]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    ownerBundleID = resolvedBundleID
                    ownerName = resolvedName
                    ownerCache[ownerPath] = (resolvedBundleID, resolvedName)
                }
            }

            let fallbackName = bundleID.isEmpty ? "Unknown App" : bundleID
            let displayName = [ownerName, application?.localizedName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? fallbackName

            let isRunningOutput = (try? readUInt32(objectID, selector: kAudioProcessPropertyIsRunningOutput) != 0) ?? false
            // Device lists are only needed for processes currently producing
            // output; idle processes would just add HAL round trips to every
            // health check.
            let outputDeviceIDs: [AudioDeviceID] = isRunningOutput
                ? ((try? readObjectIDs(
                    objectID,
                    address: propertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                    operation: "Reading process output devices"
                )) ?? [])
                : []

            return AudioProcessInfo(
                id: objectID,
                pid: pid,
                bundleIdentifier: bundleID,
                owningAppBundleIdentifier: ownerBundleID,
                applicationName: displayName,
                outputDeviceIDs: outputDeviceIDs,
                isRunningOutput: isRunningOutput
            )
        }
        .sorted { $0.pid < $1.pid }
    }

    /// Resolves this app's own Core Audio process object so the universal tap
    /// can exclude it. Failing to exclude ourselves would create a feedback
    /// loop, so callers treat a missing object as a hard error.
    func ownProcessObjectID() throws -> AudioObjectID {
        var pid = getpid()
        var address = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var byteCount = UInt32(MemoryLayout<AudioObjectID>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(
                systemObject,
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                &pid,
                &byteCount,
                &objectID
            ),
            operation: "Locating this app's audio process"
        )
        guard objectID != kAudioObjectUnknown else {
            throw RelayError.cannotExcludeOwnAudio
        }
        return objectID
    }

    private static func executablePath(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// When several running-output processes all point at one hidden USB
    /// AirPods Max device, that is where macOS is actually sending their audio.
    static func sharedOutputDeviceID(processes: [AudioProcessInfo]) -> AudioDeviceID? {
        let active = processes.filter(\.isRunningOutput)
        let deviceIDs = Set(active.flatMap(\.outputDeviceIDs))
        return deviceIDs.count == 1 ? deviceIDs.first : nil
    }

    func defaultOutputDevice(for capturableProcesses: [AudioProcessInfo]) throws -> OutputDeviceInfo {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var byteCount = UInt32(MemoryLayout<AudioDeviceID>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(systemObject, &address, 0, nil, &byteCount, &deviceID),
            operation: "Finding the default output device"
        )

        guard deviceID != kAudioObjectUnknown else {
            throw RelayError.noOutputDevice
        }

        let sampleRate = try readDouble(deviceID, selector: kAudioDevicePropertyNominalSampleRate)
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max) else {
            throw CoreAudioFailure(
                operation: "Reading the output sample rate",
                status: kAudioDeviceUnsupportedFormatError
            )
        }

        return OutputDeviceInfo(
            id: deviceID,
            uid: try readString(deviceID, selector: kAudioDevicePropertyDeviceUID),
            name: try readString(deviceID, selector: kAudioObjectPropertyName),
            sampleRate: sampleRate,
            hiddenTapDevice: airPodsMaxUSBDevice(
                defaultDevice: deviceID,
                processes: capturableProcesses
            )
        )
    }

    // macOS keeps the spatial renderer on the Bluetooth identity while some
    // apps play through a hidden USB device. Tapping the Bluetooth stream
    // yields silence, so capture the hidden USB stream and still render to the
    // Bluetooth output.
    private func airPodsMaxUSBDevice(
        defaultDevice: AudioDeviceID,
        processes: [AudioProcessInfo]
    ) -> TapDevice? {
        guard let transport = try? readUInt32(defaultDevice, selector: kAudioDevicePropertyTransportType),
              transport == kAudioDeviceTransportTypeBluetooth,
              let device = Self.sharedOutputDeviceID(processes: processes),
              device != defaultDevice,
              device != kAudioObjectUnknown,
              (try? readUInt32(device, selector: kAudioDevicePropertyIsHidden)) != 0,
              (try? readUInt32(device, selector: kAudioDevicePropertyTransportType)) == kAudioDeviceTransportTypeUSB,
              let modelUID = try? readString(device, selector: kAudioDevicePropertyModelUID),
              modelUID.localizedCaseInsensitiveContains("AirPods Max"),
              let uid = try? readString(device, selector: kAudioDevicePropertyDeviceUID)
        else { return nil }
        return TapDevice(id: device, uid: uid)
    }

    /// The universal tap: every app's output destined for the selected device
    /// stream, except this relay and apps that already produce native Spatial
    /// Audio. It deliberately keeps the device stream's native format rather
    /// than enabling mixdown, which upstream found unreliable on Bluetooth.
    static func tapDescription(
        excludingProcessIDs: [AudioObjectID],
        excludingBundleIdentifiers: [String],
        outputDevice: OutputDeviceInfo,
        muted: Bool
    ) -> CATapDescription {
        // Build the description property by property. The convenience
        // initializer that takes excludingProcesses + deviceUID + stream is
        // missing before macOS 14.5, while these properties exist from 14.2.
        let description = CATapDescription()
        description.name = "Spatialize All"
        description.processes = excludingProcessIDs
        description.isExclusive = true
        description.isMixdown = false
        description.isMono = false
        description.isPrivate = true
        description.muteBehavior = muted ? .mutedWhenTapped : .unmuted
        description.deviceUID = outputDevice.tapDeviceUID
        description.stream = 0
        applyBundleExclusions(excludingBundleIdentifiers, to: description)
        return description
    }

    /// macOS 26 added bundle-ID exclusions that keep an excluded app out of
    /// the tap even when it launches later. Set them through KVC and selector
    /// checks so the project still builds with Xcode 16.4 against older SDKs;
    /// on older macOS the selectors are absent and process exclusions plus
    /// tap rebuilds handle everything.
    private static func applyBundleExclusions(
        _ bundleIdentifiers: [String],
        to description: CATapDescription
    ) {
        guard !bundleIdentifiers.isEmpty else { return }
        let bundleSelector = NSSelectorFromString("setBundleIDs:")
        let restoreSelector = NSSelectorFromString("setProcessRestoreEnabled:")
        guard description.responds(to: bundleSelector),
              description.responds(to: restoreSelector) else { return }
        description.setValue(bundleIdentifiers, forKey: "bundleIDs")
        description.setValue(true, forKey: "processRestoreEnabled")
    }

    func createTap(
        excludingProcessIDs: [AudioObjectID],
        excludingBundleIdentifiers: [String],
        outputDevice: OutputDeviceInfo,
        muted: Bool
    ) throws -> AudioObjectID {
        let description = Self.tapDescription(
            excludingProcessIDs: excludingProcessIDs,
            excludingBundleIdentifiers: excludingBundleIdentifiers,
            outputDevice: outputDevice,
            muted: muted
        )
        var tapID = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioFailure.check(
            AudioHardwareCreateProcessTap(description, &tapID),
            operation: muted ? "Creating the muted system audio tap" : "Creating the system audio tap"
        )
        return tapID
    }

    func tapUID(_ tapID: AudioObjectID) throws -> String {
        try readString(tapID, selector: kAudioTapPropertyUID)
    }

    func tapFormat(_ tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = propertyAddress(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var byteCount = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &byteCount, &format),
            operation: "Reading the process tap format"
        )
        return format
    }

    func createAggregateDevice(tapUID: String) throws -> AudioObjectID {
        let aggregateUID = "com.spatializeall.app.aggregate.\(UUID().uuidString)"
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUID,
            kAudioSubTapDriftCompensationKey: true
        ]
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Spatialize All Capture",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry]
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        try CoreAudioFailure.check(
            AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID),
            operation: "Creating the private tap device"
        )
        return aggregateID
    }

    @discardableResult
    func destroyAggregateDevice(_ deviceID: AudioObjectID) -> OSStatus {
        guard deviceID != kAudioObjectUnknown else { return noErr }
        return AudioHardwareDestroyAggregateDevice(deviceID)
    }

    @discardableResult
    func destroyTap(_ tapID: AudioObjectID) -> OSStatus {
        guard tapID != kAudioObjectUnknown else { return noErr }
        return AudioHardwareDestroyProcessTap(tapID)
    }

    /// Restores direct process audio even if a lower-level callback cannot be
    /// destroyed immediately. This is the teardown path's last-resort safety net.
    @discardableResult
    func unmuteTap(_ tapID: AudioObjectID) -> OSStatus {
        guard tapID != kAudioObjectUnknown else { return noErr }

        var address = propertyAddress(kAudioTapPropertyDescription)
        var description: CATapDescription?
        var byteCount = UInt32(MemoryLayout<CATapDescription?>.size)
        let readStatus = withUnsafeMutablePointer(to: &description) { pointer in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &byteCount, pointer)
        }
        guard readStatus == noErr else { return readStatus }
        guard let description else { return kAudioHardwareUnspecifiedError }

        description.muteBehavior = .unmuted
        var updatedDescription: CATapDescription? = description
        byteCount = UInt32(MemoryLayout<CATapDescription?>.size)
        return withUnsafePointer(to: &updatedDescription) { pointer in
            AudioObjectSetPropertyData(tapID, &address, 0, nil, byteCount, pointer)
        }
    }

    private func readObjectIDs(
        _ objectID: AudioObjectID,
        address: AudioObjectPropertyAddress,
        operation: String
    ) throws -> [AudioObjectID] {
        var address = address
        let stride = MemoryLayout<AudioObjectID>.stride

        // Process and device lists can grow between the size query and read.
        for attempt in 0..<3 {
            var byteCount: UInt32 = 0
            try CoreAudioFailure.check(
                AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &byteCount),
                operation: "\(operation) size"
            )
            guard byteCount > 0 else { return [] }
            guard Int(byteCount) % stride == 0 else {
                throw CoreAudioFailure(
                    operation: operation,
                    status: kAudioHardwareBadPropertySizeError
                )
            }

            let allocatedByteCount = byteCount
            var objectIDs = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(byteCount) / stride)
            let status = objectIDs.withUnsafeMutableBytes { bytes in
                AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, bytes.baseAddress!)
            }
            if status == kAudioHardwareBadPropertySizeError, attempt < 2 { continue }
            try CoreAudioFailure.check(status, operation: operation)
            guard byteCount <= allocatedByteCount, Int(byteCount) % stride == 0 else {
                throw CoreAudioFailure(
                    operation: operation,
                    status: kAudioHardwareBadPropertySizeError
                )
            }
            // A shrinking list may successfully return fewer objects.
            return Array(objectIDs.prefix(Int(byteCount) / stride))
        }
        throw CoreAudioFailure(
            operation: operation,
            status: kAudioHardwareBadPropertySizeError
        )
    }

    private func readPID(_ objectID: AudioObjectID) throws -> pid_t {
        var address = propertyAddress(kAudioProcessPropertyPID)
        var value: pid_t = 0
        var byteCount = UInt32(MemoryLayout<pid_t>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio process identifier"
        )
        return value
    }

    private func readUInt32(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> UInt32 {
        var address = propertyAddress(selector)
        var value: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio property"
        )
        return value
    }

    private func readDouble(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> Double {
        var address = propertyAddress(selector)
        var value: Float64 = 0
        var byteCount = UInt32(MemoryLayout<Float64>.size)
        try CoreAudioFailure.check(
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, &value),
            operation: "Reading an audio property"
        )
        return value
    }

    private func readString(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) throws -> String {
        var address = propertyAddress(selector)
        // These HAL string properties return a retained CFString. Express that
        // ownership explicitly when writing through the untyped C API.
        var value: Unmanaged<CFString>?
        var byteCount = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &byteCount, pointer)
        }
        let string = value?.takeRetainedValue()
        try CoreAudioFailure.check(status, operation: "Reading an audio property")
        guard let string else {
            throw CoreAudioFailure(operation: "Reading an audio property", status: kAudioHardwareUnspecifiedError)
        }
        return string as String
    }
}
