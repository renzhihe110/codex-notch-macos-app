import AppKit
import ApplicationServices
import Foundation

// 把选中的任务交给其来源应用。
final class JumpRouter {
    private let workspace: NSWorkspace
    private let codexBundleIdentifier = "com.openai.codex"
    private let codexApplicationURL = URL(fileURLWithPath: "/Applications/Codex.app")
    private let codexExecutableCandidates = ["/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
    // 点击可能连续触发。串行执行 Orca 导航，保证切工作区和选标签页成对完成。
    private let orcaNavigationQueue = DispatchQueue(label: "local.codex.notch.orca-navigation", qos: .userInitiated)
    private let orcaUnreadReader = CodexOfficialUnreadReader(localHostOnly: true)
    private var latestJumpID = UUID()

    init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    // 使用官方 Shift+Esc 操作，不写入 Codex 的持久化文件或局部伪造已读状态。
    func clearAllUnread(completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            completion(.failure(.clearUnreadFailed("请在系统设置 → 隐私与安全性 → 辅助功能中允许 Codex 悬浮助手，然后再次点击按钮。")))
            return
        }
        latestJumpID = UUID()
        openInstalledCodexApp { [weak self] didOpen in
            DispatchQueue.main.async {
                guard let self else { return }
                guard didOpen, let app = NSRunningApplication.runningApplications(withBundleIdentifier: self.codexBundleIdentifier).first else {
                    completion(.failure(.clearUnreadFailed("无法打开 Codex，请先启动 Codex 后重试。")))
                    return
                }
                app.activate(options: [.activateIgnoringOtherApps])
                self.sendClearUnreadShortcut(to: app, attemptsRemaining: 15, completion: completion)
            }
        }
    }

    // 等待目标应用进入前台后定向发送按键，避免快捷键落入其他应用或悬浮面板。
    private func sendClearUnreadShortcut(to app: NSRunningApplication, attemptsRemaining: Int, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            guard !app.isTerminated, app.isActive else {
                if !app.isTerminated && attemptsRemaining > 1 {
                    self.sendClearUnreadShortcut(to: app, attemptsRemaining: attemptsRemaining - 1, completion: completion)
                } else {
                    completion(.failure(.clearUnreadFailed("Codex 未能进入前台，请打开 Codex 后重试。")))
                }
                return
            }
            guard let source = CGEventSource(stateID: .privateState), let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true), let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false) else {
                completion(.failure(.clearUnreadFailed("无法发送清除快捷键，请在 Codex 中按 Shift + Esc。")))
                return
            }
            keyDown.flags = .maskShift
            keyUp.flags = .maskShift
            keyDown.postToPid(app.processIdentifier)
            keyUp.postToPid(app.processIdentifier)
            // 这里只确认快捷键已发送，界面由后续官方未读快照刷新。
            completion(.success(()))
        }
    }

    func jump(to session: CodexSession, fromCompletionPopup: Bool = false, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let jumpID = UUID()
        latestJumpID = jumpID
        // 完成事件可能早于 Orca 列表刷新，点击时用原始线程 ID 查找当前会话。
        if fromCompletionPopup {
            orcaNavigationQueue.async { [weak self] in
                let target = session.orcaTarget ?? OrcaStoreReader.completionTarget(for: session)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.latestJumpID == jumpID else {
                        return
                    }
                    if let target {
                        self.openOrca(target: target, jumpID: jumpID, fromCompletionPopup: true, completion: completion)
                    } else {
                        self.openCodex(to: session, completion: completion)
                    }
                }
            }
            return
        }
        if let target = session.orcaTarget {
            openOrca(target: target, jumpID: jumpID, fromCompletionPopup: false, completion: completion)
            return
        }
        openCodex(to: session, completion: completion)
    }

    // 侧边聊天跳转到所属主线程；深链与终端兜底使用同一目标。
    private func openCodex(to session: CodexSession, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let threadID = session.attachedMainThreadID ?? session.id
        if openThreadDeepLink(threadID: threadID) {
            activateCodexAppSoon(completion: completion)
            return
        }
        openInstalledCodexApp { [weak self] didOpen in
            guard let self else { return }
            if didOpen, self.openThreadDeepLink(threadID: threadID) {
                self.activateCodexAppSoon(completion: completion)
            } else {
                self.resumeWithVisibleTerminal(threadID: threadID, completion: completion)
            }
        }
    }

    private func openOrca(target: OrcaSessionTarget, jumpID: UUID, fromCompletionPopup: Bool, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let runningApplication = OrcaChatNavigator.runningApplication()
        if let runningApplication, runningApplication.isActive || runningApplication.activate(options: [.activateIgnoringOtherApps]) {
            navigateOrca(to: target, in: runningApplication, jumpID: jumpID, fromCompletionPopup: fromCompletionPopup, completion: completion)
            return
        }

        guard let url = runningApplication?.bundleURL ?? OrcaCLI.installedApplicationURL else {
            completion(.failure(.orcaUnavailable))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.openApplication(at: url, configuration: configuration) { [weak self] application, error in
            guard let self else {
                return
            }
            guard let application, error == nil else {
                completion(.failure(.orcaUnavailable))
                return
            }
            self.navigateOrca(to: target, in: application, jumpID: jumpID, fromCompletionPopup: fromCompletionPopup, completion: completion)
        }
    }

    private func navigateOrca(to target: OrcaSessionTarget, in application: NSRunningApplication, jumpID: UUID, fromCompletionPopup: Bool, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let processID = application.processIdentifier
        orcaNavigationQueue.async {
            switch target {
            case .application:
                completion(fromCompletionPopup ? .failure(.orcaTaskUnavailable) : .success(()))
                return
            case .chat(let sessionID, let worktreeID):
                guard OrcaChatNavigator.focus(sessionID: sessionID, worktreeID: worktreeID, processID: processID) else {
                    completion(.failure(.orcaTaskUnavailable))
                    return
                }
            case .terminal(_, let worktreeID, let paneKey):
                guard OrcaCLI.focusTerminal(worktreeID: worktreeID, paneKey: paneKey) else {
                    completion(fromCompletionPopup ? .failure(.orcaTaskUnavailable) : .success(()))
                    return
                }
            }
            // 完成弹窗定位后停留在 Orca；Codex 的已读确认需要切换前台应用。
            guard !fromCompletionPopup, let threadID = OrcaStoreReader.codexThreadID(for: target),
                  self.orcaUnreadReader.isLocalThreadUnread(threadID, locateDatabase: true) == true else {
                completion(.success(()))
                return
            }
            DispatchQueue.main.async {
                self.acknowledgeCodexThread(threadID, from: application, jumpID: jumpID, completion: completion)
            }
        }
    }

    // 由 Codex 自己查看并确认对应本地线程，完成后恢复用户刚定位到的 Orca 窗口。
    private func acknowledgeCodexThread(_ threadID: String, from orca: NSRunningApplication, jumpID: UUID, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        guard latestJumpID == jumpID else {
            return
        }
        guard orca.isActive, let url = codexThreadDeepLinkURL(threadID: threadID, localOnly: true) else {
            completion(.success(()))
            return
        }
        let codexURL = workspace.urlForApplication(withBundleIdentifier: codexBundleIdentifier) ?? codexApplicationURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.open([url], withApplicationAt: codexURL, configuration: configuration) { [weak self] codex, error in
            DispatchQueue.main.async {
                guard let self, self.latestJumpID == jumpID else {
                    return
                }
                guard let codex, error == nil else {
                    completion(.failure(.orcaCodexReadUnconfirmed))
                    return
                }
                self.waitForCodexRead(threadID, orca: orca, codex: codex, jumpID: jumpID, deadline: .now() + 3, completion: completion)
            }
        }
    }

    private func waitForCodexRead(_ threadID: String, orca: NSRunningApplication, codex: NSRunningApplication, jumpID: UUID, deadline: DispatchTime, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        orcaNavigationQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else {
                return
            }
            let didRead = self.orcaUnreadReader.isLocalThreadUnread(threadID) == false
            DispatchQueue.main.async {
                guard self.latestJumpID == jumpID else {
                    return
                }
                if let activeApp = self.workspace.frontmostApplication,
                   activeApp.processIdentifier != codex.processIdentifier,
                   activeApp.processIdentifier != orca.processIdentifier {
                    completion(.success(()))
                    return
                }
                if didRead || DispatchTime.now() >= deadline {
                    if codex.isActive && !orca.isTerminated {
                        _ = orca.activate(options: [.activateIgnoringOtherApps])
                    }
                    completion(didRead ? .success(()) : .failure(.orcaCodexReadUnconfirmed))
                    return
                }
                self.waitForCodexRead(threadID, orca: orca, codex: codex, jumpID: jumpID, deadline: deadline, completion: completion)
            }
        }
    }

    // 深链只能接受 UUID 形态的本地 conversation id，避免把异常字符串塞进 URL。
    private func codexThreadDeepLinkURL(threadID: String, localOnly: Bool = false) -> URL? {
        let trimmedID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isUUIDLike(trimmedID) else { return nil }
        if localOnly {
            return URL(string: "codex://threads/\(trimmedID)?hostId=local")
        }
        return URL(string: "codex://threads/\(trimmedID)")
    }

    // 按 Codex App parser 的 UUID 规则做轻量校验，兼容 UUIDv7。
    private func isUUIDLike(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil
    }

    // 打开 thread 深链，把会话选择交给 Codex App 自己的 deep link handler。
    private func openThreadDeepLink(threadID: String) -> Bool {
        guard let url = codexThreadDeepLinkURL(threadID: threadID) else { return false }
        return workspace.open(url)
    }

    // URL scheme 负责切换路由，短延迟后补一次激活，确保前台看到目标会话。
    private func activateCodexAppSoon(completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.activateRunningCodexApp()
            completion(.success(()))
        }
    }

    // 只激活已经运行的 Codex App，不再打开根 deep link 干扰目标 thread。
    private func activateRunningCodexApp() {
        if let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: codexBundleIdentifier).first {
            runningApp.activate(options: [.activateIgnoringOtherApps])
        }
    }

    // 依次尝试 bundle id 与固定路径候选，真正是否可打开交给 NSWorkspace 判断。
    private func openInstalledCodexApp(completion: @escaping (Bool) -> Void) {
        if let bundleURL = workspace.urlForApplication(withBundleIdentifier: codexBundleIdentifier) {
            openApplication(at: bundleURL, completion: completion)
            return
        }
        openApplication(at: codexApplicationURL, completion: completion)
    }

    // 使用 NSWorkspace 打开应用；这里不打开根 scheme，避免覆盖目标 thread 深链。
    private func openApplication(at url: URL, completion: @escaping (Bool) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.openApplication(at: url, configuration: configuration) { _, error in
            guard error == nil else {
                completion(false)
                return
            }
            completion(true)
        }
    }

    // 通过 Terminal 打开可交互窗口运行 resume，避免后台进程吞掉用户交互。
    private func resumeWithVisibleTerminal(threadID: String, completion: @escaping (Result<Void, JumpRouterError>) -> Void) {
        let command = terminalResumeCommand(threadID: threadID)
        let script = """
        on run argv
            tell application "Terminal"
                activate
                do script item 1 of argv
            end tell
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, command]
        process.terminationHandler = { process in
            DispatchQueue.main.async {
                if process.terminationStatus == 0 {
                    completion(.success(()))
                } else {
                    completion(.failure(.unavailable(threadID: threadID)))
                }
            }
        }
        do {
            try process.run()
        } catch {
            completion(.failure(.unavailable(threadID: threadID)))
        }
    }

    // 优先使用 GUI App 内置 CLI，再尝试常见安装路径，最后退回 env 查找。
    private func codexExecutableParts() -> [String] {
        for path in codexExecutableCandidates where FileManager.default.isExecutableFile(atPath: path) {
            return [path]
        }
        return ["/usr/bin/env", "codex"]
    }

    // 拼出给终端执行的命令，每个参数都独立 shell quote。
    private func terminalResumeCommand(threadID: String) -> String {
        (codexExecutableParts() + ["resume", threadID]).map(shellQuoted).joined(separator: " ")
    }

    // 使用 POSIX 单引号规则保护任意参数内容。
    private func shellQuoted(_ value: String) -> String {
        if value.isEmpty { return "''" }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

}

// 给 UI 提供短错误，同时保留完整 thread id 方便用户手动处理。
enum JumpRouterError: LocalizedError {
    case unavailable(threadID: String)
    case orcaUnavailable
    case orcaTaskUnavailable
    case orcaCodexReadUnconfirmed
    // 清除操作保留具体失败原因，便于用户处理权限或应用状态。
    case clearUnreadFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let threadID):
            return "跳转失败，thread: \(threadID)"
        case .orcaUnavailable:
            return "无法打开 Orca"
        case .orcaTaskUnavailable:
            return "Orca 已打开，未能定位到此任务"
        case .orcaCodexReadUnconfirmed:
            return "已定位 Orca，未能确认对应 Codex 聊天已读"
        case .clearUnreadFailed(let message):
            return message
        }
    }
}
