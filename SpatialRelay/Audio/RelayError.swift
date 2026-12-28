import Foundation

enum RelayError: LocalizedError {
    case unsupportedMac
    case noOutputDevice
    case cannotExcludeOwnAudio
    case unsupportedTapFormat(String)
    case rendererFailed(String)
    case captureFailed(String)
    case audioCaptureNotReceiving
    case cleanupFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedMac:
            "Spatial Audio on Mac requires Apple silicon."
        case .noOutputDevice:
            "macOS has no default audio output device."
        case .cannotExcludeOwnAudio:
            "Spatialize All could not identify its own audio output to keep it out of the capture. Audio was left untouched."
        case .unsupportedTapFormat(let detail):
            "The output produced an audio format this relay cannot handle (\(detail))."
        case .rendererFailed(let detail):
            "The spatial audio renderer stopped (\(detail)). Direct app audio has been restored."
        case .captureFailed(let detail):
            "Audio capture failed (\(detail))."
        case .audioCaptureNotReceiving:
            "Other apps are playing, but Spatialize All is not receiving their audio (permission may be denied)."
        case .cleanupFailed(let detail):
            "Spatialize All could not fully release the audio tap (\(detail)). It attempted to restore direct audio; quit and reopen the app before retrying."
        }
    }
}
