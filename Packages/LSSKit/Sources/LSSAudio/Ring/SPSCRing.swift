import Synchronization

/// Lock-free single-producer / single-consumer ring of Float samples.
/// The IOProc writes (memcpy only, RT-01); the pump task reads.
public final class SPSCRing: @unchecked Sendable {
    private let buffer: UnsafeMutablePointer<Float>
    public let capacity: Int
    private let writeIndex = Atomic<Int>(0)  // total samples written
    private let readIndex = Atomic<Int>(0)   // total samples read
    private let overflowCount = Atomic<Int>(0)

    public init(capacity: Int) {
        self.capacity = capacity
        buffer = .allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
    }

    deinit { buffer.deallocate() }

    /// Real-time safe: no allocation, no locks. Drops the write if the reader is too far behind.
    public func write(_ src: UnsafePointer<Float>, count: Int) {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        guard count <= capacity - (w - r) else {
            overflowCount.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let start = w % capacity
        let first = min(count, capacity - start)
        (buffer + start).update(from: src, count: first)
        if first < count { buffer.update(from: src + first, count: count - first) }
        writeIndex.store(w + count, ordering: .releasing)
    }

    /// Reads everything available (up to `max`).
    public func read(max: Int = .max) -> [Float] {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let n = min(w - r, max)
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        let start = r % capacity
        let first = min(n, capacity - start)
        out.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.update(from: buffer + start, count: first)
            if first < n { (dst.baseAddress! + first).update(from: buffer, count: n - first) }
        }
        readIndex.store(r + n, ordering: .releasing)
        return out
    }

    /// Drops all but the newest `keep` samples (backlog cap, RT-02). Returns samples dropped.
    @discardableResult
    public func skip(keepingNewest keep: Int) -> Int {
        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let drop = (w - r) - keep
        guard drop > 0 else { return 0 }
        readIndex.store(r + drop, ordering: .releasing)
        return drop
    }

    public var available: Int { writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .relaxed) }
    public var totalWritten: Int { writeIndex.load(ordering: .acquiring) }
    public var overflows: Int { overflowCount.load(ordering: .relaxed) }
}
