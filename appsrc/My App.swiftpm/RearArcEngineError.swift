import Foundation

/// Every way the core engine can fail, as typed errors (no silent failures, no force-unwraps).
enum RearArcEngineError: Error, CustomStringConvertible {
    case notPrepared                              // API used before prepare()
    case invalidFormat                            // AVAudioFormat could not be built
    case sessionConfigurationFailed(Error)        // AVAudioSession category/activation failed
    case engineStartFailed(Error)                 // AVAudioEngine.start() threw (route busy, no output, ...)
    case environmentDisabled                      // makeSource() used on an engine built without the environment node

    var description: String {
        switch self {
        case .notPrepared: return "engine not prepared; call prepare() first"
        case .invalidFormat: return "could not create an audio format for the graph"
        case .sessionConfigurationFailed(let e): return "audio session configuration failed: \(e)"
        case .engineStartFailed(let e): return "engine failed to start: \(e)"
        case .environmentDisabled: return "the Apple environment node is disabled for this engine"
        }
    }
}
