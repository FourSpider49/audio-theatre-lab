import Foundation

/// The test suites reachable from the UI. Each one prints plain-language lines to the console.
enum CheckSuite: String, CaseIterable, Identifiable {
    case eightD = "8D Check"             // left, right, own simple-model 8D orbit (baseline)
    case hrtf8D = "8D HRTF"              // orbit with real HRTFs: dry, + room reflections, + late reverb
    case spatial = "Spatial Check"       // camera head tracking, real HRTFs in a virtual room (with A/B room off/on)
    case apple = "Apple 3D"              // Apple's environment node (known to crash on this setup)

    var id: String { rawValue }
}
