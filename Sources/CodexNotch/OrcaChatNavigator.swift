import AppKit
import Darwin
import Foundation

// 使用本机 Orca 运行时选择已有的原生聊天标签页。
enum OrcaChatNavigator {
    // 从运行时 PID 获取主应用，包内 CLI 用于区分桌面应用和辅助程序。
    static func runningApplication() -> NSRunningApplication? {
        guard let runtime = OrcaLocalRuntime.load(),
              let application = NSRunningApplication(processIdentifier: runtime.pid),
              !application.isTerminated, let bundleURL = application.bundleURL,
              FileManager.default.isExecutableFile(atPath: OrcaCLI.bundledExecutablePath(in: bundleURL)) else {
            return nil
        }
        return application
    }

    static func focus(sessionID: String, worktreeID: String, processID: Int32) -> Bool {
        guard let runtime = OrcaLocalRuntime.load(), runtime.pid == processID else {
            return false
        }

        let worktree = "id:\(worktreeID)"
        let tabs: Tabs? = runtime.request("session.tabs.list", params: ["worktree": worktree])
        guard let tab = tabs?.tabs.first(where: { $0.type == "agent-session" && $0.sessionId == sessionID }) else {
            return false
        }

        // 先让 Orca 的渲染器切到工作区，再选中标签页，跨工作区时顺序不能颠倒。
        let reveal: Reveal? = runtime.request("terminal.reveal", params: ["worktreeId": worktreeID, "tabId": tab.id])
        guard reveal?.reveal.navigated == true else {
            return false
        }

        let selected: Tabs? = runtime.request("session.tabs.activate", params: ["worktree": worktree, "tabId": tab.id, "navigation": "host"])
        return selected?.tabs.contains(where: { $0.id == tab.id && $0.sessionId == sessionID }) == true
    }

    private struct Tabs: Decodable {
        let tabs: [Tab]
    }

    private struct Tab: Decodable {
        let id: String
        let type: String
        let sessionId: String?
    }

    private struct Reveal: Decodable {
        let reveal: Navigation

        struct Navigation: Decodable {
            let navigated: Bool
        }
    }
}

// 与 Orca CLI 使用同一个本机 Unix socket 协议。鉴权信息只发给已核验的 Orca 进程。
private struct OrcaLocalRuntime: Decodable {
    let pid: Int32
    let authToken: String
    let transports: [Transport]

    struct Transport: Decodable {
        let kind: String
        let endpoint: String
    }

    static func load() -> OrcaLocalRuntime? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/orca/orca-runtime.json")
        guard let data = try? Data(contentsOf: url),
              let runtime = try? JSONDecoder().decode(Self.self, from: data),
              runtime.pid > 0, !runtime.authToken.isEmpty else {
            return nil
        }
        return runtime
    }

    func request<Payload: Decodable>(_ method: String, params: [String: String]) -> Payload? {
        let request = Request(id: UUID().uuidString, authToken: authToken, method: method, params: params)
        guard var message = try? JSONEncoder().encode(request), let connection = openConnection() else {
            return nil
        }
        defer { try? connection.close() }
        message.append(0x0A)

        // 每次调用读取一个换行分隔的回复，限制单帧大小。
        do {
            try connection.write(contentsOf: message)
            var reply = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            let limit = 1_048_576
            while reply.count < limit {
                let length = min(buffer.count, limit - reply.count)
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(connection.fileDescriptor, bytes.baseAddress, length)
                }
                guard count > 0 else {
                    return nil
                }
                let chunk = buffer.prefix(count)
                if let newline = chunk.firstIndex(of: 0x0A) {
                    reply.append(contentsOf: chunk[..<newline])
                    let response = try JSONDecoder().decode(Reply<Payload>.self, from: reply)
                    return response.ok && response.id == request.id ? response.result : nil
                }
                reply.append(contentsOf: chunk)
            }
        } catch {
            return nil
        }
        return nil
    }

    private func openConnection() -> FileHandle? {
        guard let endpoint = transports.first(where: { $0.kind == "unix" })?.endpoint,
              endpoint.hasPrefix("/"), !endpoint.utf8.contains(0) else {
            return nil
        }

        var address = sockaddr_un()
        let path = endpoint.utf8CString
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.count <= capacity else {
            return nil
        }
        let addressLength = MemoryLayout<sockaddr_un>.size - capacity + path.count
        address.sun_len = UInt8(addressLength)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            path.withUnsafeBufferPointer { pathBytes in
                buffer.copyBytes(from: UnsafeRawBufferPointer(pathBytes))
            }
        }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            return nil
        }
        let connection = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        let timeoutLength = socklen_t(MemoryLayout<timeval>.size)
        var noSIGPIPE: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutLength) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutLength) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return nil
        }

        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(addressLength))
            }
        }
        var peerPID: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard status == 0, getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &size) == 0,
              peerPID == pid else {
            return nil
        }
        return connection
    }

    private struct Request: Encodable {
        let id: String
        let authToken: String
        let method: String
        let params: [String: String]
    }

    private struct Reply<Payload: Decodable>: Decodable {
        let id: String
        let ok: Bool
        let result: Payload?
    }
}
