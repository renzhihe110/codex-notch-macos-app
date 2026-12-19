import Foundation

// 表示会话当前需要在 notch 中呈现的最小状态颜色。
enum SessionStatus: String, Equatable {
    case red
    case yellow
    case green
}

// 任务生命周期与颜色分开保存，未知和停止状态都不能作为完成依据。
enum SessionLifecycle: String, Equatable { case unknown, running, waitingInput, completed, stopped, failed }

// 主线程和侧边栏会话按 Codex 的附属关系区分，与任务生命周期独立。
enum SessionThreadKind: String, Equatable {
    case main = "主线程"
    case sidebar = "侧边栏"
}

// 表示会话里更需要用户注意的原因，供 UI 文案和本地通知复用。
enum SessionAttention: String, Equatable {
    case waitingInput
    case stalled

    var shortLabel: String {
        switch self {
        case .waitingInput:
            return "等待输入"
        case .stalled:
            return "可能停滞"
        }
    }

    var notificationTitle: String {
        switch self {
        case .waitingInput:
            return "Codex 等待你处理"
        case .stalled:
            return "Codex 会话可能停滞"
        }
    }
}

// Orca 原生聊天和终端分别保留精确定位所需的会话 ID 和 pane。
enum OrcaSessionTarget: Equatable {
    case application
    case chat(sessionID: String, worktreeID: String)
    case terminal(sessionID: String, worktreeID: String, paneKey: String)
}

// 承载单个任务的轻量展示模型，Codex 的事件和 Orca 的跳转信息各自来自原始数据源。
struct CodexSession: Identifiable, Equatable {
    let id: String
    // Codex 任务列表生成的短标题；旧数据库可能没有该字段。
    let name: String?
    // 缺少附属关系字段时保持未知，不把旧数据库或索引兜底误标为主线程。
    let threadKind: SessionThreadKind?
    // 侧边聊天所属的最上层主线程 ID，关联无法解析时为空。
    let attachedMainThreadID: String?
    let title: String
    let cwd: String
    // 创建时间保留原始元数据，最后活动时间用于可见任务排序、文案和状态判断。
    let createdAt: Date
    let updatedAt: Date
    let lastEvent: String?
    let errorHint: String?
    // 最近一条自然语言对话短句，供收起态和展开态摘要展示。
    let latestMessage: String?
    // 最近 task_complete 事件自己的完成时间，避免把 thread 元数据更新时间误当作新完成。
    let completionEventAt: Date?
    // 保存当前轮次的可信状态及事件活动时间，避免日志空窗或元数据更新改写完成判定。
    let lifecycle: SessionLifecycle
    let lastActivityAt: Date?
    var status: SessionStatus
    var attention: SessionAttention?
    var turnID: String? = nil
    var orcaTurnIDs: Set<String> = []
    var linkedCodexThreadID: String? = nil
    var orcaTarget: OrcaSessionTarget? = nil

    // Orca 执行时也会写入 Codex 日志。只有确认是另一轮且时间更晚，才切换标题、来源和跳转。
    func hasNewerCodexState(than orca: CodexSession) -> Bool {
        guard let turnID, !orca.orcaTurnIDs.isEmpty, !orca.orcaTurnIDs.contains(turnID),
              lifecycle != .unknown, let eventAt = lifecycle == .completed ? completionEventAt : lastActivityAt else {
            return false
        }
        return eventAt > orca.updatedAt
    }

    // 所有完成计数、未读状态和弹窗统一要求明确的完成事件及时间。
    var isCompleted: Bool { lifecycle == .completed && completionEventAt != nil }

    // Orca 的 done 可用于显示完成状态，但不提供 Codex 的完成事件时间。
    var isListCompleted: Bool { isCompleted || (orcaTarget != nil && lifecycle == .completed) }

    var sourceLabel: String { orcaTarget == nil ? "Codex" : "Orca" }

    // 未知和已停止使用独立文案，避免黄色统一显示运行中、绿色统一显示完成。
    var statusLabel: String {
        if let attention {
            return attention.shortLabel
        }
        switch lifecycle {
        case .unknown:
            return "状态未知"
        case .running:
            return "运行中"
        case .waitingInput:
            return "等待输入"
        case .completed:
            return isListCompleted ? "已完成" : "状态未知"
        case .stopped:
            return "已停止"
        case .failed:
            return "失败"
        }
    }

    // 主标题优先对齐 Codex 的 name，缺失时回退原始 title 和工作目录。
    var displayTitle: String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty { return trimmedName }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? cwdHint : trimmedTitle
    }

    // 副标题只补充与主标题不同的原始 title，避免旧库和 fallback 数据重复显示。
    var displaySourceTitle: String? {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty || trimmedTitle == displayTitle ? nil : trimmedTitle
    }

    // 将完整工作目录压缩成最后一级目录名，便于 notch 小空间展示。
    var cwdHint: String {
        if orcaTarget != nil {
            return cwd
        }
        return URL(fileURLWithPath: cwd).lastPathComponent.isEmpty ? cwd : URL(fileURLWithPath: cwd).lastPathComponent
    }

    // 提供最近活动的中文相对时间文案，避免 UI 直接格式化 Date。
    var activityText: String {
        if orcaTarget != nil && updatedAt.timeIntervalSince1970 == 0 {
            return "时间未知"
        }
        let seconds = max(0, Int(Date().timeIntervalSince(updatedAt)))
        if seconds < 60 { return "刚刚" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        return "\(hours) 小时前"
    }
}

// 承载本地自然日内的真实 Token 汇总，缓存输入作为输入的排他子类单独展示。
struct TodayTokenUsage: Equatable {
    let dayStart: Date
    let inputTokens: Int64
    let cachedInputTokens: Int64
    let outputTokens: Int64
    let includedThreadCount: Int
    let excludedThreadCount: Int
    let updatedAt: Date?
    let errorMessage: String?

    static func empty(dayStart: Date) -> TodayTokenUsage {
        TodayTokenUsage(dayStart: dayStart, inputTokens: 0, cachedInputTokens: 0, outputTokens: 0, includedThreadCount: 0, excludedThreadCount: 0, updatedAt: nil, errorMessage: nil)
    }

    var nonCachedInputTokens: Int64 {
        max(0, inputTokens - cachedInputTokens)
    }

    var totalTokens: Int64 {
        inputTokens + outputTokens
    }

    var isComplete: Bool {
        excludedThreadCount == 0 && errorMessage == nil
    }

    // 占比统一使用总 Token 作分母，零用量时稳定返回 0。
    func share(of value: Int64) -> Double {
        guard totalTokens > 0 else { return 0 }
        return Double(value) / Double(totalTokens)
    }

    // 读取失败时保留同一天最后完整数值，同时明确标记当前统计不完整。
    func markedIncomplete(_ message: String) -> TodayTokenUsage {
        TodayTokenUsage(dayStart: dayStart, inputTokens: inputTokens, cachedInputTokens: cachedInputTokens, outputTokens: outputTokens, includedThreadCount: includedThreadCount, excludedThreadCount: max(1, excludedThreadCount), updatedAt: updatedAt, errorMessage: message)
    }
}

struct OrcaReadConfirmation: Equatable {
    let completedAt: Date
    let readAt: Date
}

struct OrcaTaskSnapshot: Equatable {
    var sessions: [CodexSession] = []
    var readCodexThreads: [String: OrcaReadConfirmation] = [:]
}

// 汇总 notch 当前需要展示的会话列表和整体状态。
struct NotchState: Equatable {
    static let floatingSessionLimit = 15

    let sessions: [CodexSession]
    let aggregateStatus: SessionStatus
    let lastUpdatedAt: Date
    let todayTokenUsage: TodayTokenUsage
    // 保留 reader 的首条错误，供收起态和展开态提示。
    let errorMessage: String?
    var orcaTasks = OrcaTaskSnapshot()

    // 按确切来源和线程 ID 去重，避免标题或工作目录相同的独立任务被合并。
    var listSessions: [CodexSession] {
        // Orca 快照按更新时间降序排列。同一线程只保留最新关联，缺少关联时保留 Codex。
        var merged: [CodexSession] = []
        var linkedThreads = Set<String>()
        for orca in orcaTasks.sessions {
            guard let threadID = orca.linkedCodexThreadID else {
                merged.append(orca)
                continue
            }
            guard linkedThreads.insert(threadID).inserted else {
                continue
            }
            if let codex = sessions.first(where: { $0.id.lowercased() == threadID }), codex.hasNewerCodexState(than: orca) {
                merged.append(codex)
            } else {
                merged.append(orca)
            }
        }
        // 恢复聊天后线程 ID 可能改变。已包含在 Orca 聊天中的旧轮次不再单列为 Codex。
        merged.append(contentsOf: sessions.filter { session in
            if linkedThreads.contains(session.id.lowercased()) {
                return false
            }
            guard let turnID = session.turnID else {
                return true
            }
            return !orcaTasks.sessions.contains { $0.orcaTurnIDs.contains(turnID) }
        })
        return merged.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                return lhs.id > rhs.id
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
}
