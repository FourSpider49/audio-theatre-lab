import Foundation
import os

/// Console-only diagnostics.
/// - `event`  prints immediately (rare things: errors, route changes). Never call from a render thread.
/// - `count` / `gauge` / `sample` are cheap aggregators, printed as ONE line per tag every second.
///   Keys look like "AUDIO.drift_ms" (TAG.name).
final class DiagnosticsLogger: @unchecked Sendable {
    static let shared = DiagnosticsLogger()

    private let lock = NSLock()
    private var counters: [String: Int] = [:]
    private var gauges: [String: Double] = [:]
    private var samples: [String: [Double]] = [:]
    private let queue = DispatchQueue(label: "diagnostics.flush", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var thermalObserver: NSObjectProtocol?
    private var flushCount = 0
    private let startDate = Date()

    private init() {}

    // MARK: - Recording

    func event(_ tag: String, _ message: String) {
        print("\(stamp()) [\(tag)] \(message)")
    }

    /// One line with the memory the app can still use, for finding what makes memory grow.
    func memory(_ label: String) {
        event("MEM", "\(label): \(os_proc_available_memory() / 1_048_576) MB still available")
    }

    func count(_ key: String, _ n: Int = 1) {
        lock.lock(); counters[key, default: 0] += n; lock.unlock()
    }

    func gauge(_ key: String, _ value: Double) {
        lock.lock(); gauges[key] = value; lock.unlock()
    }

    func sample(_ key: String, _ value: Double) {
        lock.lock(); samples[key, default: []].append(value); lock.unlock()
    }

    // MARK: - Reporting

    func startReporting() {
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.flush() }
            t.resume()
            timer = t
        }
        if thermalObserver == nil {
            thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.event("SYS", "thermal state -> \(Self.thermalName())")
            }
        }
        event("SYS", "diagnostics started")
    }

    private func flush() {
        lock.lock()
        let c = counters, g = gauges, s = samples
        counters.removeAll(keepingCapacity: true)
        gauges.removeAll(keepingCapacity: true)
        samples.removeAll(keepingCapacity: true)
        lock.unlock()

        var lines: [String: [String]] = [:]
        func split(_ key: String) -> (tag: String, name: String) {
            guard let dot = key.firstIndex(of: ".") else { return ("MISC", key) }
            return (String(key[..<dot]), String(key[key.index(after: dot)...]))
        }
        for (k, v) in c.sorted(by: { $0.key < $1.key }) {
            let p = split(k); lines[p.tag, default: []].append("\(p.name)=\(v)")
        }
        for (k, v) in g.sorted(by: { $0.key < $1.key }) {
            let p = split(k); lines[p.tag, default: []].append("\(p.name)=\(String(format: "%.2f", v))")
        }
        for (k, v) in s.sorted(by: { $0.key < $1.key }) where !v.isEmpty {
            let a = v.sorted()
            let p50 = a[a.count / 2]
            let p95 = a[min(a.count - 1, Int(Double(a.count) * 0.95))]
            let p = split(k)
            lines[p.tag, default: []].append("\(p.name)=\(String(format: "%.1f/%.1f/%.1f", p50, p95, a[a.count - 1]))(p50/p95/max)")
        }

        flushCount += 1
        // While idle, only print the SYS line every 5 s.
        if lines.isEmpty && flushCount % 5 != 0 { return }

        let mem = os_proc_available_memory() / 1_048_576
        lines["SYS", default: []].append(
            "thermal=\(Self.thermalName()) mem_free=\(mem)MB lowpower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)")

        for tag in lines.keys.sorted() {
            print("\(stamp()) [\(tag)] " + lines[tag]!.joined(separator: " "))
        }
    }

    // MARK: - Helpers

    private func stamp() -> String {
        let e = Date().timeIntervalSince(startDate)
        return String(format: "%02d:%06.3f", Int(e) / 60, e.truncatingRemainder(dividingBy: 60))
    }

    private static func thermalName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
