#if canImport(Accelerate)
import Accelerate
#endif
import Foundation
import os

/// Single-producer/single-consumer append-only sample buffer.
///
/// The producer is CoreAudio's realtime render thread, where allocating or
/// blocking risks a dropout. Storage is therefore preallocated once, and all
/// mutable state is protected by `os_unfair_lock` — safe to take from a
/// realtime thread because its uncontended fast path never makes a syscall,
/// unlike `pthread_mutex`/`NSLock`. (Not `Synchronization.Atomic`: that type
/// is macOS 15+ only, and this needs to run on Sonoma.)
public final class AudioSampleSink: @unchecked Sendable {
    public let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock: os_unfair_lock_t

    private var writeIndexValue = 0
    private var levelBitsValue: UInt32 = 0
    private var overflowedValue = false

    /// - Parameter seconds: how much audio to reserve room for. Reaching this
    ///   boundary is exposed through `isAtCapacity` so the coordinator can
    ///   stop capture and process every sample retained by the sink instead of
    ///   silently continuing a truncated recording.
    public init(seconds: Double = 600, sampleRate: Double = 16_000) {
        let requestedCapacity: Int
        if seconds.isFinite, sampleRate.isFinite, seconds > 0, sampleRate > 0 {
            let raw = seconds * sampleRate
            if raw.isFinite, raw < Double(Int.max / MemoryLayout<Float>.stride) {
                requestedCapacity = Int(raw)
            } else {
                requestedCapacity = 0
            }
        } else {
            requestedCapacity = 0
        }
        let allocationCount = max(1, requestedCapacity)
        guard let rawStorage = calloc(allocationCount, MemoryLayout<Float>.stride) else {
            fatalError("AudioSampleSink failed to allocate \(allocationCount) Float samples via calloc")
        }
        capacity = requestedCapacity
        storage = rawStorage.bindMemory(to: Float.self, capacity: allocationCount)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        free(storage)
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: - Producer (realtime audio thread)

    /// Appends samples and updates the level meter. Realtime-safe.
    public func append(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }

        os_unfair_lock_lock(lock)

        let start = writeIndexValue
        let room = capacity - start
        guard room > 0 else {
            overflowedValue = true
            os_unfair_lock_unlock(lock)
            return
        }
        let n = min(count, room)
        if n < count { overflowedValue = true }

        storage.advanced(by: start).update(from: samples, count: n)
        writeIndexValue = start + n

        let rms: Float
        #if canImport(Accelerate)
        var meanSquare: Float = 0
        vDSP_measqv(samples, 1, &meanSquare, vDSP_Length(n))
        rms = meanSquare.squareRoot()
        #else
        var sumOfSquares: Float = 0
        for i in 0..<n { sumOfSquares += samples[i] * samples[i] }
        rms = (sumOfSquares / Float(n)).squareRoot()
        #endif
        let safeRMS = rms.isFinite ? rms : 0
        levelBitsValue = safeRMS.bitPattern

        os_unfair_lock_unlock(lock)
    }

    // MARK: - Consumer

    public var count: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return writeIndexValue
    }

    public var didOverflow: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return overflowedValue
    }

    /// True as soon as the final available slot has been written. Unlike
    /// `didOverflow`, this does not wait for a later callback to discover that
    /// samples would have to be discarded.
    public var isAtCapacity: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return writeIndexValue >= capacity
    }

    /// Raw RMS of the most recent buffer, roughly 0...1.
    public var level: Float {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return Float(bitPattern: levelBitsValue)
    }

    /// Perceptual 0...1 level suitable for driving a meter, mapping roughly
    /// -50 dBFS...0 dBFS onto the full range.
    public var normalizedLevel: Float {
        let rms = level
        guard rms.isFinite, rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        guard db.isFinite else { return 0 }
        return min(1, max(0, (db + 50) / 50))
    }

    /// Copies out everything written so far.
    public func drain() -> [Float] {
        drain(last: capacity)
    }

    /// Copies at most the last `maxSamples` samples without resetting the sink.
    /// Nonpositive limits return an empty snapshot. As with `drain()`, reset
    /// must not run concurrently: the published prefix is otherwise immutable
    /// while the producer appends beyond it, so copying needs no audio lock.
    public func drain(last maxSamples: Int) -> [Float] {
        os_unfair_lock_lock(lock)
        let end = writeIndexValue
        os_unfair_lock_unlock(lock)
        let n = min(end, max(0, maxSamples))
        guard n > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: storage.advanced(by: end - n), count: n))
    }

    /// Rewinds for a new recording. Only safe while the producer is stopped.
    public func reset() {
        os_unfair_lock_lock(lock)
        writeIndexValue = 0
        levelBitsValue = 0
        overflowedValue = false
        os_unfair_lock_unlock(lock)
    }
}
