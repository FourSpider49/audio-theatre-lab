import Foundation

enum PlaybackMode: String, CaseIterable, Identifiable {
    case eightD = "8D"
    case spatial = "Spatial"
    case stereo = "Stereo"            // plain stereo, exactly like a normal music player (no spatial processing)
    var id: String { rawValue }
}
