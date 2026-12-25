import Foundation

/// Lightweight, non-blocking ADB shell execution helpers over an already-authenticated `AdbConnection`.
/// Never blocks the dedicated scrcpy video/audio/control streams (uses isolated short-lived `shell:` ADB streams).
public extension AdbConnection {
    /// Executes a single read-only or controlled ADB shell command and returns trimmed UTF-8 stdout.
    func executeShell(_ command: String, timeoutSeconds: TimeInterval = 4.0) async throws -> String {
        let stream = try await openStream(destination: "shell:\(command)", timeoutSeconds: timeoutSeconds)
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var output = Data()
                output.reserveCapacity(1024)
                for await chunk in stream.incomingData {
                    if Task.isCancelled { break }
                    output.append(chunk)
                    if output.count >= 128 * 1024 {
                        break
                    }
                    if Date() > deadline {
                        break
                    }
                }
                await stream.close()
                return String(data: output, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0.2, timeoutSeconds) * 1_000_000_000))
                await stream.close()
                throw AdbError.timeout
            }
            guard let result = try await group.next() else {
                await stream.close()
                throw AdbError.timeout
            }
            group.cancelAll()
            return result
        }
    }

    /// Measures round-trip ADB shell echo latency in milliseconds (direct LAN + ADB RTT probe).
    /// Returns `nil` if the connection is busy or unavailable; never fabricates RTT values.
    func measureShellRttMs(timeoutSeconds: TimeInterval = 2.0) async -> Double? {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            let reply = try await executeShell("echo 1", timeoutSeconds: timeoutSeconds)
            guard reply.contains("1") else { return nil }
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - start) * 1000.0
            return (elapsedMs >= 0 && elapsedMs < 10_000) ? elapsedMs : nil
        } catch {
            return nil
        }
    }
}
