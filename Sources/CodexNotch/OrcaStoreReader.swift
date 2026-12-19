import Foundation
import SQLite3

// 列表和终端定位复用本机 Orca CLI。进程只在后台队列运行。
enum OrcaCLI {
    private static let applicationURLs = [
        URL(fileURLWithPath: "/Applications/Orca.app", isDirectory: true),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Orca.app", isDirectory: true),
    ]

    static var installedApplicationURL: URL? {
        applicationURLs.first { FileManager.default.isExecutableFile(atPath: bundledExecutablePath(in: $0)) }
    }

    static func bundledExecutablePath(in applicationURL: URL) -> String {
        applicationURL.appendingPathComponent("Contents/Resources/bin/orca").path
    }

    static func output(for arguments: [String]) -> Data? {
        let candidates = applicationURLs.map { bundledExecutablePath(in: $0) } + [
            "/opt/homebrew/bin/orca",
            "/usr/local/bin/orca",
        ]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments + ["--environment", "local", "--json"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }

        // 先排空 stdout，再等待退出，避免较长的列表塞满管道。
        let timeout = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 4, execute: timeout)
        defer { timeout.cancel() }
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    // 终端句柄随 Orca 运行期变化，点击时用工作区和 pane 查找当前句柄。
    static func focusTerminal(worktreeID: String, paneKey: String) -> Bool {
        let selector = worktreeID.hasPrefix("folder:") ? worktreeID : "id:\(worktreeID)"
        guard let data = output(for: ["terminal", "list", "--worktree", selector]),
              let response = try? JSONDecoder().decode(OrcaResponse<TerminalList>.self, from: data),
              let terminal = response.result.terminals.first(where: {
                  $0.worktreeId == worktreeID && "\($0.tabId):\($0.leafId)" == paneKey
              }) else {
            return false
        }
        guard let data = output(for: ["terminal", "switch", "--terminal", terminal.handle]),
              let response = try? JSONDecoder().decode(OrcaResponse<TerminalSwitch>.self, from: data) else {
            return false
        }
        return response.result.focus.navigated
    }

    private struct TerminalList: Decodable {
        let terminals: [Terminal]
    }

    private struct TerminalSwitch: Decodable {
        let focus: Navigation

        struct Navigation: Decodable {
            let navigated: Bool
        }
    }

    private struct Terminal: Decodable {
        let worktreeId: String
        let tabId: String
        let leafId: String
        let handle: String
    }
}

private struct OrcaResponse<Payload: Decodable>: Decodable {
    let result: Payload
}

enum OrcaStoreReader {
    private static let supportDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/orca", isDirectory: true)
    private static let chatDatabase = supportDirectory.appendingPathComponent("agent-session-domain.db")
    private static let terminalDatabase = supportDirectory.appendingPathComponent("agent-hooks/agent-identities.db")

    static func loadSnapshot() -> OrcaTaskSnapshot {
        let agents = loadAgents()
        var seen = Set<String>()
        var sessions: [CodexSession] = []
        for agent in agents.sorted(by: { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) }) {
            guard var session = agent.displaySession, seen.insert(session.id).inserted else {
                continue
            }
            // 仅解析候选卡片的当前关联，历史 handle 可能已经被其他聊天复用。
            if agent.agent == "codex", let target = session.orcaTarget {
                session.linkedCodexThreadID = codexThreadID(for: target)
                if case .chat(let sessionID, _) = target {
                    session.orcaTurnIDs = codexTurnIDs(sessionID: sessionID)
                }
            }
            sessions.append(session)
            if sessions.count == NotchState.floatingSessionLimit {
                break
            }
        }
        return OrcaTaskSnapshot(sessions: sessions, readCodexThreads: readCodexThreads(for: agents))
    }

    // Orca 按 pane 记录已读时间。只有已读时间覆盖当前完成轮次才允许同步。
    private static func readCodexThreads(for agents: [Agent]) -> [String: OrcaReadConfirmation] {
        guard !agents.isEmpty, let readMarks = loadReadMarks() else {
            return [:]
        }

        var confirmations: [String: OrcaReadConfirmation] = [:]
        for agent in agents where agent.agent == "codex" && agent.state == "done" {
            guard let paneKey = agent.paneKey, let completedAt = agent.updatedAt, completedAt > 0,
                  let readAt = readMarks.acknowledgedAgentsByPaneKey?[paneKey], readAt >= completedAt,
                  readMarks.manuallyUnreadTurnsByPaneKey?[paneKey] == nil,
                  let target = agent.displaySession?.orcaTarget, let threadID = codexThreadID(for: target) else {
                continue
            }
            let confirmation = OrcaReadConfirmation(completedAt: Date(timeIntervalSince1970: completedAt / 1000), readAt: Date(timeIntervalSince1970: readAt / 1000))
            if let previous = confirmations[threadID], (previous.completedAt, previous.readAt) >= (confirmation.completedAt, confirmation.readAt) {
                continue
            }
            confirmations[threadID] = confirmation
        }
        return confirmations
    }

    private static func loadReadMarks() -> ReadMarks? {
        let decoder = JSONDecoder()
        let indexURL = supportDirectory.appendingPathComponent("orca-profile-index.json")
        guard let data = try? Data(contentsOf: indexURL), let index = try? decoder.decode(ProfileIndex.self, from: data),
              index.activeProfileId.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        let database = supportDirectory.appendingPathComponent("profiles/\(index.activeProfileId)/profile-state.db")
        let query = "SELECT payload FROM profile_state_documents WHERE domain IN (SELECT value FROM json_each(?1))"
        guard let payload = queryTextValues(in: database, inputIDs: ["ui"], sql: query).first else {
            return nil
        }
        return try? decoder.decode(ReadMarks.self, from: Data(payload.utf8))
    }

    // 用当前聊天 handle 和本机终端关联反查 Orca，历史 handle 可能被多条聊天共享。
    static func completionTarget(for session: CodexSession) -> OrcaSessionTarget? {
        let threadIDs = Set([session.id.lowercased()])
        let chatIDs = queryTextValues(in: chatDatabase, inputIDs: threadIDs, sql: """
            SELECT session_id FROM agent_session_records
            WHERE json_extract(record_json, '$.providerHandleChain[#-1].handle.provider') = 'codex'
              AND lower(json_extract(record_json, '$.providerHandleChain[#-1].handle.threadId')) IN (SELECT value FROM json_each(?1))
            """)
        let terminalIDs = queryTextValues(in: terminalDatabase, inputIDs: threadIDs, sql: """
            SELECT orca_session_id FROM provider_links
            WHERE agent = 'codex' AND execution_host = 'local'
              AND lower(provider_session_id) IN (SELECT value FROM json_each(?1))
            """)
        if chatIDs.isEmpty && terminalIDs.isEmpty {
            return nil
        }

        let matches = loadAgents().compactMap { agent -> CodexSession? in
            guard agent.agent == "codex", var orca = agent.displaySession, let target = orca.orcaTarget else {
                return nil
            }
            switch target {
            case .chat(let sessionID, _) where chatIDs.contains(sessionID):
                orca.orcaTurnIDs = codexTurnIDs(sessionID: sessionID)
                return orca
            case .terminal(let sessionID, _, _) where terminalIDs.contains(sessionID):
                return orca
            default:
                return nil
            }
        }
        // 弹窗与任务列表使用同一时间规则，避免旧的 Orca 关联截走新完成的 Codex 轮次。
        guard let latest = matches.max(by: { $0.updatedAt < $1.updatedAt }), !session.hasNewerCodexState(than: latest) else {
            return nil
        }
        return latest.orcaTarget
    }

    // 只读取当前聊天历史中的主轮次，包括恢复聊天时沿用的旧轮次。
    private static func codexTurnIDs(sessionID: String) -> Set<String> {
        let sql = """
            SELECT item.provider_turn_id
            FROM journal_chat_state AS chat
            JOIN journal_items AS item ON item.session_id = chat.session_id AND item.epoch = chat.epoch
            WHERE chat.session_id IN (SELECT value FROM json_each(?1))
              AND item.turn_marker = 1 AND item.root = 1
              AND item.provider_turn_id IS NOT NULL AND item.provider_turn_id != ''
            """
        return queryTextValues(in: chatDatabase, inputIDs: [sessionID], sql: sql)
    }

    private static func loadAgents() -> [Agent] {
        guard let data = OrcaCLI.output(for: ["agent", "list"]),
              let response = try? JSONDecoder().decode(OrcaResponse<AgentList>.self, from: data) else {
            return []
        }
        return response.result.agents
    }

    // 查看会话时读最新关联。恢复过的聊天只确认当前 handle，终端只有唯一的本机链接才清除未读。
    static func codexThreadID(for target: OrcaSessionTarget) -> String? {
        let threadIDs: Set<String>
        switch target {
        case .application:
            return nil
        case .chat(let sessionID, _):
            threadIDs = queryTextValues(
                in: chatDatabase,
                inputIDs: [sessionID],
                sql: """
                    SELECT lower(json_extract(record_json, '$.providerHandleChain[#-1].handle.threadId'))
                    FROM agent_session_records
                    WHERE session_id IN (SELECT value FROM json_each(?1))
                      AND json_extract(record_json, '$.providerHandleChain[#-1].handle.provider') = 'codex'
                    """
            )
        case .terminal(let sessionID, _, _):
            threadIDs = queryTextValues(
                in: terminalDatabase,
                inputIDs: [sessionID],
                sql: """
                    SELECT lower(provider_session_id) FROM provider_links
                    WHERE agent = 'codex' AND execution_host = 'local'
                      AND orca_session_id IN (SELECT value FROM json_each(?1))
                    """
            )
        }
        guard threadIDs.count == 1, let threadID = threadIDs.first, UUID(uuidString: threadID) != nil else {
            return nil
        }
        return threadID
    }

    private static func queryTextValues(in url: URL, inputIDs: Set<String>, sql: String) -> Set<String> {
        guard !inputIDs.isEmpty, let ids = try? JSONEncoder().encode(inputIDs),
              let scope = String(data: ids, encoding: .utf8) else {
            return []
        }

        // 停用的 WAL 库可能没有共享内存文件，直接读取已落盘的数据。
        let hasWAL = FileManager.default.fileExists(atPath: url.path + "-wal")
        let path = hasWAL ? url.path : url.absoluteString + "?immutable=1"
        var database: OpaquePointer?
        let result = sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        defer { sqlite3_close(database) }
        guard result == SQLITE_OK else {
            return []
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, scope, -1, transient) == SQLITE_OK else {
            return []
        }

        var values = Set<String>()
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            if let value = sqlite3_column_text(statement, 0) {
                values.insert(String(cString: value))
            }
            stepResult = sqlite3_step(statement)
        }
        return stepResult == SQLITE_DONE ? values : []
    }

    private struct ProfileIndex: Decodable {
        let activeProfileId: String
    }

    private struct ReadMarks: Decodable {
        let acknowledgedAgentsByPaneKey: [String: TimeInterval]?
        let manuallyUnreadTurnsByPaneKey: [String: TimeInterval]?
    }

    private struct AgentList: Decodable {
        let agents: [Agent]
    }

    private struct Agent: Decodable {
        let orcaSessionId: String?
        let kind: String?
        let agent: String?
        let state: String?
        let workspace: String?
        let worktreeId: String?
        let paneKey: String?
        let title: String?
        let updatedAt: TimeInterval?

        var displaySession: CodexSession? {
            // 终端首次上报会话 ID 后才具备准确的去重身份。
            guard let orcaSessionId, !orcaSessionId.isEmpty else {
                return nil
            }
            let target: OrcaSessionTarget
            if kind == "chat", let worktreeId, !worktreeId.isEmpty {
                target = .chat(sessionID: orcaSessionId, worktreeID: worktreeId)
            } else if kind == "terminal", let worktreeId, !worktreeId.isEmpty, let paneKey, !paneKey.isEmpty {
                target = .terminal(sessionID: orcaSessionId, worktreeID: worktreeId, paneKey: paneKey)
            } else {
                target = .application
            }

            let (lifecycle, color) = displayStatus
            let date = Date(timeIntervalSince1970: (updatedAt ?? 0) / 1000)
            let workspaceName = workspace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let sessionTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return CodexSession(
                id: "orca:\(orcaSessionId)",
                name: nil,
                threadKind: nil,
                attachedMainThreadID: nil,
                title: sessionTitle.isEmpty ? "Orca 会话" : sessionTitle,
                cwd: workspaceName.isEmpty ? "Orca" : workspaceName,
                createdAt: date,
                updatedAt: date,
                lastEvent: nil,
                errorHint: nil,
                latestMessage: nil,
                completionEventAt: nil,
                lifecycle: lifecycle,
                lastActivityAt: nil,
                status: color,
                attention: lifecycle == .waitingInput ? .waitingInput : nil,
                orcaTarget: target
            )
        }

        private var displayStatus: (SessionLifecycle, SessionStatus) {
            switch state {
            case "working":
                return (.running, .yellow)
            case "blocked", "waiting":
                return (.waitingInput, .red)
            case "done":
                return (.completed, .green)
            default:
                return (.unknown, .yellow)
            }
        }
    }
}
