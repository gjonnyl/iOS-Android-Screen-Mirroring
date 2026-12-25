import Foundation

public enum AdbSyncError: Error, LocalizedError {
    case sendFailed(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .sendFailed(let msg): return "推送服务端失败：\(msg)"
        case .invalidResponse: return "ADB SYNC 返回了无效响应。"
        }
    }
}

/// Implements the ADB sync: protocol to push scrcpy-server.jar to Android devices.
public final class AdbSyncService: Sendable {
    private let connection: AdbConnection

    public init(connection: AdbConnection) {
        self.connection = connection
    }

    public func pushFile(
        data: Data,
        remotePath: String,
        mode: UInt32 = 0o644,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let stream = try await connection.openStream(destination: "sync:")

        let pathSpec = "\(remotePath),\(mode)"
        guard let pathBytes = pathSpec.data(using: .utf8) else {
            throw AdbSyncError.sendFailed("无效的目标路径")
        }

        var sendHeader = Data()
        sendHeader.append(contentsOf: "SEND".utf8)
        sendHeader.appendLittleEndian(UInt32(pathBytes.count))
        sendHeader.append(pathBytes)
        try await stream.write(sendHeader)

        let chunkSize = 64 * 1024
        var offset = 0
        let total = max(1, data.count)
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            let chunk = data.subdata(in: offset..<end)

            var chunkHeader = Data(capacity: 8 + chunk.count)
            chunkHeader.append(contentsOf: "DATA".utf8)
            chunkHeader.appendLittleEndian(UInt32(chunk.count))
            chunkHeader.append(chunk)

            try await stream.write(chunkHeader)
            offset = end
            onProgress?(Double(offset) / Double(total))
        }

        var doneHeader = Data(capacity: 8)
        doneHeader.append(contentsOf: "DONE".utf8)
        doneHeader.appendLittleEndian(UInt32(Date().timeIntervalSince1970))
        try await stream.write(doneHeader)

        var responseBuffer = Data()
        for await chunk in stream.incomingData {
            responseBuffer.append(chunk)
            if responseBuffer.count >= 8 {
                let status = String(data: responseBuffer.prefix(4), encoding: .utf8)
                if status == "OKAY" {
                    break
                } else if status == "FAIL" {
                    let msgLen = Int(responseBuffer.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                    })
                    if responseBuffer.count >= 8 + msgLen {
                        break
                    }
                } else {
                    break
                }
            }
        }

        guard responseBuffer.count >= 4 else {
            await stream.close()
            throw AdbSyncError.invalidResponse
        }

        let status = String(data: responseBuffer.prefix(4), encoding: .utf8)
        if status == "FAIL" {
            var msg = "未知同步错误"
            if responseBuffer.count >= 8 {
                let msgLen = Int(responseBuffer.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                })
                if responseBuffer.count >= 8 + msgLen {
                    msg = String(data: responseBuffer.subdata(in: 8..<(8 + msgLen)), encoding: .utf8) ?? msg
                }
            }
            await stream.close()
            throw AdbSyncError.sendFailed(msg)
        } else if status != "OKAY" {
            await stream.close()
            throw AdbSyncError.invalidResponse
        }

        var quitHeader = Data(capacity: 8)
        quitHeader.append(contentsOf: "QUIT".utf8)
        quitHeader.appendLittleEndian(UInt32(0))
        try? await stream.write(quitHeader)
        await stream.close()
    }
}
