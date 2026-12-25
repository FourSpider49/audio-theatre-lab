import Foundation

/// Plain values describing one 8D "look". Orbit/reverb changes apply instantly;
/// crossoverHz is applied on the next play/seek.
struct Preset: Identifiable, Hashable {
    let id: String
    let name: String
    var period: Double               // seconds per full orbit
    var radius: Float                // metres from the head (kept constant -> no level pumping)
    var heightWobble: Float          // vertical amplitude in metres
    var wobblePeriod: Double         // seconds per wobble cycle
    var speedVariation: Double       // 0...0.9: orbit speeds up/slows down once per lap (0 = robotic)
    var stereoOffsetDegrees: Double  // L/R sources sit +/- this angle around the orbit angle
    var reverbBlend: Float           // 0...100 per-source reverb send (externalisation)
    var crossoverHz: Double          // below this, audio stays centred and does not orbit
    var roomLevel: Float = 0.5       // level of the early reflections of the virtual room (0 = dry HRTF only)

    /// Matches the "8D HRTF" test that sounded right: 2 m away, steady 8 s lap, room + late reverb.
    /// The speaker pair is narrow (14 degrees) so the music behaves like one orb circling your head.
    static let hrtfTest = Preset(id: "hrtfTest", name: "HRTF Test", period: 8, radius: 2.0,
                                 heightWobble: 0, wobblePeriod: 11, speedVariation: 0,
                                 stereoOffsetDegrees: 14, reverbBlend: 18, crossoverHz: 140, roomLevel: 0.5)

    static let classic = Preset(id: "classic", name: "Classic", period: 8, radius: 2.0,
                                heightWobble: 0.15, wobblePeriod: 11, speedVariation: 0.25,
                                stereoOffsetDegrees: 30, reverbBlend: 15, crossoverHz: 140)
    static let wide = Preset(id: "wide", name: "Wide", period: 12, radius: 3.0,
                             heightWobble: 0.20, wobblePeriod: 13, speedVariation: 0.20,
                             stereoOffsetDegrees: 40, reverbBlend: 20, crossoverHz: 140)
    static let subtle = Preset(id: "subtle", name: "Subtle", period: 18, radius: 1.5,
                               heightWobble: 0.10, wobblePeriod: 17, speedVariation: 0.15,
                               stereoOffsetDegrees: 20, reverbBlend: 10, crossoverHz: 140)
    static let fast = Preset(id: "fast", name: "Fast", period: 4.5, radius: 2.0,
                             heightWobble: 0.20, wobblePeriod: 7, speedVariation: 0.20,
                             stereoOffsetDegrees: 30, reverbBlend: 12, crossoverHz: 140)

    static let all: [Preset] = [.hrtfTest, .classic, .wide, .subtle, .fast]
}
