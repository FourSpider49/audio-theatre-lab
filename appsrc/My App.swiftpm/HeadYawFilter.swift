import Foundation

/// Smooths the camera's head angle and looks a little ahead to hide the camera + Bluetooth delay. Thread-safe.
///
/// Tuned with tools/head_prediction_sim*.py (simulated head motion, 30 fps camera, noise, 180 ms audio latency):
///   - The speed used for prediction is taken from the SMOOTHED angle (3 Hz), not from raw frame differences.
///     Raw differences are so noisy that looking ahead made the sound field wobble 3x more when you held still.
///   - Prediction fades in only above ~8 deg/s (fully on at 30 deg/s), so a still head gives a still sound field.
///   - ~100 ms of look-ahead beat longer ones: longer amplifies noise faster than it removes delay.
/// Result in the simulation: wobble when still 0.58 -> 0.18 deg, and slightly lower tracking error while turning.
final class HeadYawFilter {
    var minCutoffHz = 1.2                 // smoothing when the head is still
    var beta = 0.05                       // opens the smoothing in fast turns
    var derivativeCutoffHz = 1.0          // raw speed estimate: only used to open the smoothing
    var velocityCutoffHz = 3.0            // speed estimate used for prediction (from the smoothed angle)
    var leadSeconds = 0.10                // extra look-ahead on top of the frame's age
    var gateLowDegreesPerSecond = 8.0     // below this speed: no prediction
    var gateHighDegreesPerSecond = 30.0   // above this speed: full prediction

    private let lock = NSLock()
    private var rawPrevious: Double?
    private var smoothed = 0.0
    private var previousSmoothed = 0.0
    private var rawVelocity = 0.0         // degrees per second, from raw differences
    private var smoothVelocity = 0.0      // degrees per second, from the smoothed angle
    private var lastStamp = 0.0

    func reset() {
        lock.lock()
        rawPrevious = nil
        smoothed = 0
        previousSmoothed = 0
        rawVelocity = 0
        smoothVelocity = 0
        lock.unlock()
    }

    func update(rawDegrees x: Double, timestamp t: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let previous = rawPrevious else {
            rawPrevious = x
            smoothed = x
            previousSmoothed = x
            rawVelocity = 0
            smoothVelocity = 0
            lastStamp = t
            return
        }
        guard t > lastStamp else { return }
        let dt = t - lastStamp
        rawVelocity += alpha(derivativeCutoffHz, dt) * ((x - previous) / dt - rawVelocity)
        smoothed += alpha(minCutoffHz + beta * abs(rawVelocity), dt) * (x - smoothed)
        smoothVelocity += alpha(velocityCutoffHz, dt) * ((smoothed - previousSmoothed) / dt - smoothVelocity)
        previousSmoothed = smoothed
        rawPrevious = x
        lastStamp = t
    }

    var smoothedDegrees: Double {
        lock.lock(); defer { lock.unlock() }
        return smoothed
    }

    func predictedDegrees(at now: Double) -> Double {
        lock.lock(); defer { lock.unlock() }
        let ahead = min(max(now - lastStamp + leadSeconds, 0), 0.35)
        return smoothed + smoothVelocity * ahead * gate(abs(smoothVelocity))
    }

    /// 0 while (nearly) still, 1 in a deliberate turn, smooth in between.
    private func gate(_ speed: Double) -> Double {
        let x = min(max((speed - gateLowDegreesPerSecond) / (gateHighDegreesPerSecond - gateLowDegreesPerSecond), 0), 1)
        return x * x * (3 - 2 * x)
    }

    private func alpha(_ cutoff: Double, _ dt: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }
}
