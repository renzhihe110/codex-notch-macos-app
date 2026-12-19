import AppKit
import Darwin
import Foundation

// 仅从 Orca 刷新队列调用。App Server 按回执版本更新本机线程的已读状态。
final class CodexUnreadSynchronizer {
    private let reader = CodexStoreReader()
    private var rejectedReadTimes: [String: Date] = [:]

    func synchronize(_ confirmations: [String: OrcaReadConfirmation]) {
        let pending = confirmations.filter { threadID, confirmation in
            rejectedReadTimes[threadID].map { $0 < confirmation.readAt } ?? true
        }
        guard let batch = reader.unreadReceipts(for: pending.mapValues(\.completedAt)),
              let executableURL = codexExecutableURL(),
              let server = CodexReadStateServer(executableURL: executableURL, databaseDirectory: batch.databaseDirectory),
              server.initialize() else {
            return
        }

        for (index, receipt) in batch.receipts.enumerated() {
            let requestID = 2 + index * 2
            guard let confirmation = pending[receipt.threadID],
                  let response = server.request(id: requestID, method: "thread/read", params: ["threadId": receipt.threadID]) else {
                return
            }
            if let error = response["error"] as? [String: Any], error["code"] as? Int != -32601 {
                continue
            }
            let result = response["result"] as? [String: Any]
            let readState = result?["readState"] as? [String: Any]
            let firstUnread = readState?["firstUnread"] as? [String: Any]
            guard readState?["revision"] as? String == receipt.revision, firstUnread?["type"] as? String == "turn" else {
                // 用户手动标记未读，或回执在读取后变化时，等待 Orca 的新阅读确认。
                rejectedReadTimes[receipt.threadID] = confirmation.readAt
                continue
            }

            let params: [String: Any] = ["threadId": receipt.threadID, "expectedRevision": receipt.revision, "operation": ["type": "read"]]
            guard let update = server.request(id: requestID + 1, method: "thread/readState/update", params: params) else {
                return
            }
            if let error = update["error"] as? [String: Any] {
                let data = error["data"] as? [String: Any]
                if data?["reason"] as? String == "readStateConflict" || error["code"] as? Int == -32601 {
                    rejectedReadTimes[receipt.threadID] = confirmation.readAt
                }
            } else {
                rejectedReadTimes.removeValue(forKey: receipt.threadID)
            }
        }
    }

    private func codexExecutableURL() -> URL? {
        let resources = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")?.appendingPathComponent("Contents/Resources")
        let candidates = [
            resources?.appendingPathComponent("codex-cli/CodexCLI.app/Contents/MacOS/codex"),
            resources?.appendingPathComponent("codex"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex"),
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

// 通过本地进程的标准输入输出发送单批 JSON-RPC，socket 读写有上限。
private final class CodexReadStateServer {
    private let process: Process
    private let connection: FileHandle
    private let deadline = DispatchTime.now() + 4
    private var pendingOutput = Data()

    init?(executableURL: URL, databaseDirectory: URL) {
        var descriptors: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            return nil
        }
        let connection = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let childIO = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        defer { try? childIO.close() }

        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        var noSIGPIPE: Int32 = 1
        guard fcntl(descriptors[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptors[1], F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptors[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize) == 0,
              setsockopt(descriptors[0], SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize) == 0,
              setsockopt(descriptors[0], SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return nil
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["app-server", "--stdio"]
        let userDirectory = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = userDirectory.appendingPathComponent(".codex").path
        environment["CODEX_SQLITE_HOME"] = databaseDirectory.path
        process.environment = environment
        process.currentDirectoryURL = userDirectory
        process.standardInput = childIO
        process.standardOutput = childIO
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        self.process = process
        self.connection = connection
    }

    deinit {
        try? connection.close()
        if process.isRunning {
            process.terminate()
        }
    }

    func initialize() -> Bool {
        let params: [String: Any] = [
            "clientInfo": ["name": "codex-notch", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.2"],
            "capabilities": ["experimentalApi": true],
        ]
        guard let response = request(id: 1, method: "initialize", params: params), response["result"] != nil else {
            return false
        }
        return send(["method": "initialized"])
    }

    func request(id: Int, method: String, params: [String: Any]) -> [String: Any]? {
        guard DispatchTime.now() < deadline, send(["id": id, "method": method, "params": params]) else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while DispatchTime.now() < deadline {
            if let newline = pendingOutput.firstIndex(of: 0x0A) {
                let line = pendingOutput.prefix(upTo: newline)
                pendingOutput.removeSubrange(pendingOutput.startIndex...newline)
                if let response = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], response["id"] as? Int == id {
                    return response
                }
                continue
            }
            guard pendingOutput.count < 1_048_576 else {
                return nil
            }
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(connection.fileDescriptor, bytes.baseAddress, bytes.count)
            }
            guard count > 0 else {
                return nil
            }
            pendingOutput.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }

    private func send(_ message: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else {
            return false
        }
        data.append(0x0A)
        do {
            try connection.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }
}
