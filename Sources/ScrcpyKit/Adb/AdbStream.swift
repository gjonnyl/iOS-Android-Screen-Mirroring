import Foundation

/// Represents a single multiplexed channel/stream over an ADB connection.
/// Uses a serialized FIFO write queue so concurrent callers (multi-touch, keys, clipboard)
/// never overwrite pending OKAY continuations or deadlock.
public final class AdbStream: @unchecked Sendable {
    public let localId: UInt32
    public internal(set) var remoteId: UInt32 = 0
    public internal(set) var isOpen: Bool = false

    private weak var connection: AdbConnection?
    private let continuation: AsyncStream<Data>.Continuation
    public let incomingData: AsyncStream<Data>

    private struct QueuedWrite {
        let data: Data
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var writeQueue: [QueuedWrite] = []
    private var activeWrite: CheckedContinuation<Void, Error>?
    private var maxChunkSize: Int

    init(localId: UInt32, connection: AdbConnection, maxChunkSize: Int = 64 * 1024) {
        self.localId = localId
        self.connection = connection
        self.maxChunkSize = max(4096, min(maxChunkSize, 256 * 1024))

        var cont: AsyncStream<Data>.Continuation!
        self.incomingData = AsyncStream<Data> { c in
            cont = c
        }
        self.continuation = cont
    }

    /// Called by AdbConnection when WRTE data arrives for this stream
    func receiveData(_ data: Data) {
        continuation.yield(data)
    }

    /// Called when the device sends OKAY for our stream open or pending write
    func handleOkay(remoteId: UInt32) {
        let (finishedWrite, nextWrite, rId) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, QueuedWrite?, UInt32) in
            self.remoteId = remoteId
            self.isOpen = true
            let completed = self.activeWrite
            self.activeWrite = nil

            var next: QueuedWrite?
            if !self.writeQueue.isEmpty {
                next = self.writeQueue.removeFirst()
                self.activeWrite = next?.continuation
            }
            return (completed, next, self.remoteId)
        }

        finishedWrite?.resume()

        if let nextWrite, let conn = connection {
            sendChunk(nextWrite.data, remoteId: rId, connection: conn)
        }
    }

    /// Called when the remote closes the stream
    func handleClose() {
        let (active, queued) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, [QueuedWrite]) in
            self.isOpen = false
            let a = self.activeWrite
            self.activeWrite = nil
            let q = self.writeQueue
            self.writeQueue.removeAll()
            return (a, q)
        }

        active?.resume(throwing: AdbError.streamClosed)
        for item in queued {
            item.continuation.resume(throwing: AdbError.streamClosed)
        }
        continuation.finish()
    }

    /// Send data through this stream, serialized cleanly with ADB OKAY flow control
    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }

        var offset = 0
        while offset < data.count {
            let end = min(offset + maxChunkSize, data.count)
            let chunk = data.subdata(in: offset..<end)
            try await enqueueSingleChunk(chunk)
            offset = end
        }
    }

    private func enqueueSingleChunk(_ chunk: Data) async throws {
        guard let conn = connection else {
            throw AdbError.streamClosed
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let (shouldSendNow, openState, rId) = lock.withLock { () -> (Bool, Bool, UInt32) in
                guard self.isOpen else { return (false, false, 0) }
                if self.activeWrite == nil {
                    self.activeWrite = continuation
                    return (true, true, self.remoteId)
                } else {
                    self.writeQueue.append(QueuedWrite(data: chunk, continuation: continuation))
                    return (false, true, self.remoteId)
                }
            }

            if !openState {
                continuation.resume(throwing: AdbError.streamClosed)
                return
            }

            if shouldSendNow {
                sendChunk(chunk, remoteId: rId, connection: conn)
            }
        }
    }

    private func sendChunk(_ chunk: Data, remoteId: UInt32, connection: AdbConnection) {
        Task {
            do {
                try await connection.sendWrite(localId: self.localId, remoteId: remoteId, data: chunk)
            } catch {
                let failed = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    let active = self.activeWrite
                    self.activeWrite = nil
                    return active
                }
                failed?.resume(throwing: error)
            }
        }
    }

    /// Close this stream
    public func close() async {
        let (shouldClose, rId, active, queued) = lock.withLock { () -> (Bool, UInt32, CheckedContinuation<Void, Error>?, [QueuedWrite]) in
            guard isOpen else { return (false, 0, nil, []) }
            isOpen = false
            let a = activeWrite
            activeWrite = nil
            let q = writeQueue
            writeQueue.removeAll()
            return (true, remoteId, a, q)
        }

        active?.resume(throwing: AdbError.streamClosed)
        for item in queued {
            item.continuation.resume(throwing: AdbError.streamClosed)
        }

        guard shouldClose, let conn = connection else {
            continuation.finish()
            return
        }

        await conn.sendClose(localId: localId, remoteId: rId)
        continuation.finish()
    }
}
