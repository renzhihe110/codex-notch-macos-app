import Combine
import Foundation
import SQLite3

// 只读解析 Codex 官方持久化的未读任务集合，读取失败时复用最近成功快照。
final class CodexOfficialUnreadReader {
    private static let threadReadStateKey = "electron-thread-read-state-v1"
    private static let persistedAtomStateKey = "electron-persisted-atom-state"
    private static let unreadThreadIDsKey = "unread-thread-ids-by-host-v1"
    private let codexHome: URL
    private let globalStateDatabaseURL: URL
    private let globalStateURL: URL
    private let localHostOnly: Bool
    private var threadDatabaseURL: URL?
    private var cachedFileSignature: OfficialUnreadFileSignature?
    private var cachedUnreadSessionIDs: Set<String>?

    init(codexHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex"), localHostOnly: Bool = false) {
        self.codexHome = codexHome
        self.globalStateDatabaseURL = codexHome.appendingPathComponent(".codex-global-state.sqlite")
        self.globalStateURL = codexHome.appendingPathComponent(".codex-global-state.json")
        self.localHostOnly = localHostOnly
    }

    func loadUnreadSessionIDs() -> Set<String>? {
        // SQLite 启用后以当前库为准，查询出错时保留快照，避免旧 JSON 恢复过期标记。
        if FileManager.default.fileExists(atPath: globalStateDatabaseURL.path) {
            cachedFileSignature = nil
            if let unreadSessionIDs = loadSQLiteUnreadSessionIDs() {
                cachedUnreadSessionIDs = unreadSessionIDs
            }
            return cachedUnreadSessionIDs
        }
        return loadLegacyUnreadSessionIDs()
    }

    // 本地线程可能只有 App Server 的已读回执。查看 Orca 时按线程核对两个官方来源。
    func isLocalThreadUnread(_ threadID: String, locateDatabase: Bool = false) -> Bool? {
        if locateDatabase {
            threadDatabaseURL = CodexStoreReader(codexHome: codexHome).sqliteDatabaseURLs().first
        }
        let desktopUnread = loadUnreadSessionIDs()?.contains(threadID)
        let receiptUnread = loadThreadReceiptUnread(threadID)
        if desktopUnread == true || receiptUnread == true {
            return true
        }
        if desktopUnread == false, receiptUnread == false {
            return false
        }
        return nil
    }

    private func loadThreadReceiptUnread(_ threadID: String) -> Bool? {
        guard let threadDatabaseURL else {
            return false
        }
        var database: OpaquePointer?
        let result = sqlite3_open_v2(threadDatabaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            sqlite3_close(database)
        }
        guard result == SQLITE_OK else {
            return nil
        }
        // 旧版 Codex 只使用桌面未读状态，允许回执表尚未建立。
        let sql = "SELECT first_unread_turn IS NOT NULL FROM thread_read_receipts WHERE thread_id = ?"
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else {
            let message = String(cString: sqlite3_errmsg(database))
            return message.hasPrefix("no such table:") ? false : nil
        }
        defer {
            sqlite3_finalize(statement)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, threadID, -1, transient) == SQLITE_OK else {
            return nil
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return sqlite3_column_int(statement, 0) != 0
        case SQLITE_DONE:
            return false
        default:
            return nil
        }
    }

    private func loadSQLiteUnreadSessionIDs() -> Set<String>? {
        var database: OpaquePointer?
        let openResult = sqlite3_open_v2(globalStateDatabaseURL.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        defer {
            if let database {
                sqlite3_close(database)
            }
        }
        guard openResult == SQLITE_OK, let database else {
            return nil
        }

        let sql = "SELECT value FROM settings WHERE scope = 'global' AND key = '\(Self.threadReadStateKey)'"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        // 库中尚无未读记录时按空集合发布，与查询失败区分。
        if result == SQLITE_DONE {
            return []
        }
        guard result == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else {
            return nil
        }
        let data = Data(bytes: value, count: Int(sqlite3_column_bytes(statement, 0)))
        guard let readState = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        return parseThreadReadState(readState)
    }

    // 旧版 Codex 通过原子替换写入 JSON，文件未变化时复用最近一次读取结果。
    private func loadLegacyUnreadSessionIDs() -> Set<String>? {
        guard let fileSignature = fileSignature() else {
            return cachedUnreadSessionIDs
        }
        if fileSignature == cachedFileSignature {
            return cachedUnreadSessionIDs
        }
        do {
            let data = try Data(contentsOf: globalStateURL, options: .mappedIfSafe)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return cachedUnreadSessionIDs
            }
            // 新格式存在时只读取当前未读集合，不合并可能已经过期的旧版或迁移记录。
            let unreadSessionIDs: Set<String>
            if let readStateValue = root[Self.threadReadStateKey] {
                guard let parsedIDs = parseThreadReadState(readStateValue) else {
                    return cachedUnreadSessionIDs
                }
                unreadSessionIDs = parsedIDs
            } else {
                // 旧版客户端继续读取原有字段；结构异常时保留最近成功快照。
                guard let persistedAtomState = root[Self.persistedAtomStateKey] as? [String: Any], let unreadThreadIDsByHost = persistedAtomState[Self.unreadThreadIDsKey] as? [String: [String]] else {
                    return cachedUnreadSessionIDs
                }
                unreadSessionIDs = unreadIDs(in: unreadThreadIDsByHost)
            }
            cachedFileSignature = fileSignature
            cachedUnreadSessionIDs = unreadSessionIDs
            return unreadSessionIDs
        } catch {
            return cachedUnreadSessionIDs
        }
    }

    // SQLite 与新版 JSON 沿用同一套按身份和主机分组的未读记录。
    private func parseThreadReadState(_ value: Any) -> Set<String>? {
        guard let readState = value as? [String: Any], let version = readState["version"] as? Int, version == 1, let unreadByIdentity = readState["unreadByIdentity"] as? [String: [String: [String]]] else {
            return nil
        }
        var unreadSessionIDs = Set<String>()
        for unreadThreadIDsByHost in unreadByIdentity.values {
            unreadSessionIDs.formUnion(unreadIDs(in: unreadThreadIDsByHost))
        }
        return unreadSessionIDs
    }

    private func unreadIDs(in hosts: [String: [String]]) -> Set<String> {
        if localHostOnly {
            // 旧版直接用主机 ID，新版在主机 ID 后附加配置指纹。
            return Set(hosts.filter { $0.key == "local" || $0.key.hasPrefix("local:") }.values.joined())
        }
        return Set(hosts.values.joined())
    }

    // 文件编号覆盖原子替换场景，时间和大小避免内容未变时重复解析数 MB 的 JSON。
    private func fileSignature() -> OfficialUnreadFileSignature? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: globalStateURL.path), let modificationDate = attributes[.modificationDate] as? Date, let size = (attributes[.size] as? NSNumber)?.uint64Value else { return nil }
        let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        return OfficialUnreadFileSignature(fileNumber: fileNumber, modificationDate: modificationDate, size: size)
    }
}

// 向 UI 发布 Codex 官方未读集合与当前已完成任务的交集，不再维护第二套已读状态。
final class CompletionReadStore: ObservableObject {
    static let shared = CompletionReadStore()

    @Published private(set) var unreadSessionIDs = Set<String>()

    // 官方状态读取失败时不覆盖现有快照，避免一次短暂故障把所有蓝点误清空。
    func reconcile(sessions: [CodexSession], officialUnreadSessionIDs: Set<String>?) {
        guard let officialUnreadSessionIDs else { return }
        let completedSessionIDs = Set(sessions.filter(Self.isCompleted).map(\.id))
        let nextUnreadSessionIDs = officialUnreadSessionIDs.intersection(completedSessionIDs)
        guard unreadSessionIDs != nextUnreadSessionIDs else { return }
        unreadSessionIDs = nextUnreadSessionIDs
    }

    // 只有已完成且仍在 Codex 官方未读集合中的任务显示“待查看”。
    func isUnread(_ session: CodexSession) -> Bool {
        Self.isCompleted(session) && unreadSessionIDs.contains(session.id)
    }

    // 缺少真实 task_complete 时间时不推断完成，避免元数据更新时间触发误报。
    private static func isCompleted(_ session: CodexSession) -> Bool {
        session.isCompleted
    }
}

// 记录官方状态文件版本，避免在每秒刷新周期中重复解析未变化的内容。
private struct OfficialUnreadFileSignature: Equatable {
    let fileNumber: UInt64?
    let modificationDate: Date
    let size: UInt64
}
