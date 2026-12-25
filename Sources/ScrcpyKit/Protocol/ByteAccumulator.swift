import Foundation

/// High-throughput zero-realloc-per-packet byte accumulator for 120 FPS / 20–50 Mbps video streams.
/// Eliminates the O(N) `Data(buffer.dropFirst(...))` copy per packet in high-refresh streaming.
public struct ByteAccumulator: Sendable {
    private var storage = Data()
    private var readOffset: Int = 0

    public init(initialCapacity: Int = 256 * 1024) {
        storage.reserveCapacity(initialCapacity)
    }

    public var count: Int {
        storage.count - readOffset
    }

    public var isEmpty: Bool {
        readOffset >= storage.count
    }

    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        if readOffset == storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        storage.append(data)
    }

    public func peekByte(at offset: Int = 0) -> UInt8? {
        let idx = readOffset + offset
        guard idx >= readOffset && idx < storage.count else { return nil }
        return storage[idx]
    }

    /// Returns a contiguous Data copy of the first `length` bytes without consuming them.
    public func peekData(length: Int) -> Data? {
        guard length >= 0, count >= length else { return nil }
        return storage.subdata(in: readOffset..<(readOffset + length))
    }

    /// Consumes and returns `length` bytes.
    public mutating func readData(length: Int) -> Data? {
        guard length >= 0, count >= length else { return nil }
        let out = storage.subdata(in: readOffset..<(readOffset + length))
        consume(length)
        return out
    }

    /// Discards `length` bytes from the head with amortized O(1) compaction.
    public mutating func consume(_ length: Int) {
        guard length > 0 else { return }
        readOffset = min(storage.count, readOffset + length)
        if readOffset == storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65536 && readOffset * 2 >= storage.count {
            storage.removeSubrange(0..<readOffset)
            readOffset = 0
        }
    }

    public mutating func reset() {
        storage.removeAll(keepingCapacity: true)
        readOffset = 0
    }
}
