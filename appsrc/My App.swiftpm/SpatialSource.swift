import AVFoundation

/// One mono sound source in the 3D scene. The node itself is created, attached and connected
/// (mono, HRTF) by RearArcEngine.makeSource(); this wrapper only adds the project's per-source controls.
final class SpatialSource {
    enum Role { case bass, left, right }

    let role: Role
    let player: AVAudioPlayerNode

    init(role: Role, node: AVAudioPlayerNode) {
        self.role = role
        self.player = node
        node.volume = 0.7                     // ~-3 dB headroom before the HRTF
        node.reverbBlend = 0
    }

    func setPosition(_ p: AVAudio3DPoint) { player.position = p }
    func setReverbBlend(_ percent: Float) { player.reverbBlend = percent }
}
