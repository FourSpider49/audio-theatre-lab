import Foundation

/// What the calibration learned about THIS person and THIS camera position:
/// where straight ahead is, how far the nose travels in each direction, and how much the reading wobbles.
struct HeadCalibrationProfile: Codable, Equatable {
    var centerYawDegrees: Double        // yaw reading when looking straight at the screen
    var centerVerticalRatio: Double     // nose height relative to the eye line when looking straight
    var leftLimitDegrees: Double        // how far the head turned left (positive number)
    var rightLimitDegrees: Double
    var upLimitRatio: Double            // nose travel up / down in eye-distance units
    var downLimitRatio: Double
    var noiseDegrees: Double            // wobble of the reading while holding still
    var deadzoneDegrees: Double         // movements smaller than this do nothing
    var createdAt: Date

    /// The dead zone follows the measured nose-rotation area: 7% of the average half range (so a person who turns
    /// less gets a smaller zone, and a wide range a larger one), never below 3x the measured wobble, within 1.5...8 deg.
    static func deadzone(noise: Double, left: Double, right: Double) -> Double {
        let fromArea = 0.07 * (left + right) / 2
        return min(max(max(3 * noise, fromArea), 1.5), 8.0)
    }

    /// Dead zone + per-side limit mapping. Inside the zone the output is 0; beyond it the output grows linearly and
    /// reaches the measured limit exactly at the limit, so the full range of motion is preserved.
    func apply(toYaw yaw: Double) -> Double {
        let dz = deadzoneDegrees
        let limit = max(yaw < 0 ? leftLimitDegrees : rightLimitDegrees, dz + 10)
        let a = abs(yaw)
        if a <= dz { return 0 }
        let mapped = (a - dz) * limit / (limit - dz)
        return yaw < 0 ? -mapped : mapped
    }

    var summary: String {
        String(format: "Left %.0f°, right %.0f° · dead zone ±%.1f°", leftLimitDegrees, rightLimitDegrees, deadzoneDegrees)
    }
}

/// Saved on the device, so the camera only needs to be calibrated once.
enum HeadCalibrationStore {
    private static let key = "headCalibrationProfile.v1"
    private static let skippedKey = "headCalibrationSkipped.v1"

    static func load() -> HeadCalibrationProfile? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(HeadCalibrationProfile.self, from: data)
    }

    static func save(_ profile: HeadCalibrationProfile) {
        if let data = try? JSONEncoder().encode(profile) { UserDefaults.standard.set(data, forKey: key) }
        UserDefaults.standard.set(false, forKey: skippedKey)
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }

    /// True once the person chose "Skip", so the app does not ask again at every launch.
    static var skipped: Bool {
        get { UserDefaults.standard.bool(forKey: skippedKey) }
        set { UserDefaults.standard.set(newValue, forKey: skippedKey) }
    }
}
