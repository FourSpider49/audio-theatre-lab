import Foundation
import os

/// Multi-channel single-producer / single-consumer audio FIFO.
/// The producer (feeder queue) may block briefly on the lock. The audio render thread only ever
/// try-locks and outputs silence if it loses, so it can never be made to wait.
final class AudioRing {
    let channels: Int
    let capacity: Int                              // frames, power of two
    let mask: Int
    let data: [UnsafeMutablePointer<Float>]        // one buffer per channel

    private let lockPointer: UnsafeMutablePointer<os_unfair_lock>
    private var readCount = 0                      // absolute frame counters, guarded by the lock
    private var writeCount = 0

    init(channels: Int, capacityFrames: Int) {
        var cap = 1
        while cap < capacityFrames { cap <<= 1 }
        self.channels = channels
        self.capacity = cap
        self.mask = cap - 1
        self.data = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: cap)
            p.initialize(repeating: 0, count: cap)
            return p
        }
        lockPointer = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lockPointer.initialize(to: os_unfair_lock())
    }

    deinit {
        data.forEach { $0.deallocate() }
        lockPointer.deallocate()
    }

    // MARK: Producer (non-real-time)

    func freeFrames() -> Int {
        lock(); defer { unlock() }
        return capacity - (writeCount - readCount)
    }

    func availableFrames() -> Int {
        lock(); defer { unlock() }
        return writeCount - readCount
    }

    /// Appends `frames` frames (one source pointer per channel). Returns false, writing nothing, if full.
    func write(_ sources: [UnsafePointer<Float>], frames: Int) -> Bool {
        lock(); defer { unlock() }
        guard sources.count == channels, capacity - (writeCount - readCount) >= frames else { return false }
        let start = writeCount & mask
        let first = min(frames, capacity - start)
        let bytes = MemoryLayout<Float>.size
        for c in 0..<channels {
            memcpy(data[c] + start, sources[c], first * bytes)
            if first < frames { memcpy(data[c], sources[c] + first, (frames - first) * bytes) }
        }
        writeCount += frames
        return true
    }

    // MARK: Locking

    func lock() { os_unfair_lock_lock(lockPointer) }
    func tryLock() -> Bool { os_unfair_lock_trylock(lockPointer) }
    func unlock() { os_unfair_lock_unlock(lockPointer) }

    // MARK: Consumer (caller must hold the lock)

    func availableLocked() -> Int { writeCount - readCount }
    func readIndexLocked() -> Int { readCount }
    func advanceLocked(by frames: Int) { readCount += frames }
    func resetLocked() { readCount = 0; writeCount = 0 }
}
