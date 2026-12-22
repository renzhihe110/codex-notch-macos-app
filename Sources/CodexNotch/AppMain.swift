import AppKit
import Combine
import Darwin
import SwiftUI

// 提供 SwiftUI 应用入口，实际窗口由 AppKit delegate 创建。
@main
struct CodexNotchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // 保留 SwiftUI 生命周期，但不再注册可被系统打开的空设置窗；桌面入口仍由 AppKit 管理。
        MenuBarExtra("Codex 悬浮助手", isInserted: .constant(false)) {
            EmptyView()
        }
        .commands {
            // 系统“设置…”命令复用自建窗口，避免 SwiftUI 额外创建带原生标题栏的第二个设置窗口。
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { appDelegate.openSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

// 启动时创建刘海窗口，活动时每秒刷新，空闲时由文件变化和兜底计时器驱动。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let reader = CodexStoreReader()
    // 状态日志由独立队列读取，避免 Token 全量统计延迟任务状态更新。
    private let refreshQueue = DispatchQueue(label: "local.codex.notch.refresh", qos: .utility)
    // Token reader 只在自己的串行队列访问，不与状态读取共享可变缓存。
    private let tokenReader = CodexStoreReader()
    private let tokenRefreshQueue = DispatchQueue(label: "local.codex.notch.tokens", qos: .utility)
    private let orcaRefreshQueue = DispatchQueue(label: "local.codex.notch.orca", qos: .utility)
    private let orcaTurnCache = OrcaStoreReader.TurnCache()
    private let codexUnreadSynchronizer = CodexUnreadSynchronizer()
    private let jumpRouter = JumpRouter()
    // 防止连续点击在 Codex 激活期间重复发送快捷键。
    private var isClearingUnread = false
    private let alertNotifier = SessionAlertNotifier()
    private let hotKeySettings = HotKeySettings.shared
    private let capsuleSettings = CapsuleSettings.shared
    private let completionPopupSettings = CompletionPopupSettings.shared
    // 待查看状态读取 Codex 官方持久化集合，避免主窗口与悬浮助手各自维护已读记录。
    private let completionReadStore = CompletionReadStore.shared
    private let officialUnreadReader = CodexOfficialUnreadReader()
    private let petCatalog = CodexPetCatalog.shared
    private var notchWindowController: NotchWindowController?
    private var xcodeDashboardWindowController: XcodeDashboardWindowController?
    private var statusBarItemController: StatusBarItemController?
    private var petVisibilityObserver: AnyCancellable?
    private lazy var completionPopupController = CompletionPopupController(settings: completionPopupSettings, onOpenSession: { [weak self] session in
        self?.jump(to: session, fromCompletionPopup: true)
    })
    private lazy var settingsWindowController = SettingsWindowController(settings: hotKeySettings, capsuleSettings: capsuleSettings, completionPopupSettings: completionPopupSettings, petCatalog: petCatalog)
    private var refreshTimer: Timer?
    private var statusSources: [URL: DispatchSourceFileSystemObject] = [:]
    private var lastRefresh = Date.distantPast
    private var isSleeping = false
    private var isRefreshInFlight = false
    // 忙碌期间最多合并一次状态刷新；统计结果和窗口组合仅在主线程更新。
    private var needsStatusRefresh = false
    private var backgroundRefreshTimer: Timer?
    private var isTokenRefreshInFlight = false
    private var isOrcaRefreshInFlight = false
    private var orcaTasks = OrcaTaskSnapshot()
    private var latestSnapshot: CodexStoreSnapshot?
    private var todayTokenUsage = TodayTokenUsage.empty(dayStart: Calendar.current.startOfDay(for: Date()))
    private var hasLoadedInitialSnapshot = false
    private var displayMode: EntryDisplayMode = .capsule

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        alertNotifier.requestAuthorization()
        let initialState = StatusMapper.map(sessions: [], now: Date())
        let controller = NotchWindowController(initialState: initialState, hotKeySettings: hotKeySettings, onSelectSession: { [weak self] session in
            self?.jump(to: session)
        }, onOpenSettings: { [weak self] in
            self?.openSettings()
        }, onClearAllUnread: { [weak self] in
            self?.clearAllUnread()
        }, onQuit: {
            NSApp.terminate(nil)
        }, onToggleMode: { [weak self] in
            self?.toggleDisplayMode()
        }, onDoubleHotKey: { [weak self] in
            self?.xcodeDashboardWindowController?.toggleForKeyboard()
        }, onWillReveal: { [weak self] in
            self?.xcodeDashboardWindowController?.hide()
        })
        notchWindowController = controller
        // 双击打开 IDE 时仅收起 Codex 详细面板，已钉住的小窗继续显示。
        xcodeDashboardWindowController = XcodeDashboardWindowController(onWillReveal: { [weak self] in
            self?.notchWindowController?.dismissDashboard()
        }, onOpenSettings: { [weak self] in
            self?.openSettings()
        })
        let statusController = StatusBarItemController(initialState: initialState, capsuleSettings: capsuleSettings, petCatalog: petCatalog, onActivate: { [weak self] entryFrame in
            self?.notchWindowController?.toggleFromStatusItem(entryFrame: entryFrame)
        }, onOpenSettings: { [weak self] in
            self?.openSettings()
        }, onQuit: {
            NSApp.terminate(nil)
        }, onToggleMode: { [weak self] in
            self?.toggleDisplayMode()
        })
        statusBarItemController = statusController
        // 排除宠物自身点击的外部收起事件，确保第二次单击可以稳定关闭 Dashboard。
        notchWindowController?.setExternalEntryWindow(statusController.entryWindow)
        displayMode = capsuleSettings.isPetVisible ? .capsule : .hidden
        applyDisplayMode()
        // 设置开关控制桌面入口，快捷键仍由面板控制器处理。
        petVisibilityObserver = capsuleSettings.$isPetVisible.dropFirst().sink { [weak self] isVisible in
            self?.switchDisplayMode(to: isVisible ? .capsule : .hidden)
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        startRefreshing()
    }

    private func startRefreshing() {
        refreshStatus()
        refreshTokenUsage()
        refreshOrcaTasks()
        let backgroundTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            self?.refreshTokenUsage()
            self?.refreshOrcaTasks()
        }
        backgroundRefreshTimer = backgroundTimer
        RunLoop.main.add(backgroundTimer, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopRefreshing()
    }

    @objc private func willSleep(_ notification: Notification) {
        stopRefreshing()
    }

    @objc private func didWake(_ notification: Notification) {
        guard isSleeping else {
            return
        }
        isSleeping = false
        startRefreshing()
    }

    private func stopRefreshing() {
        isSleeping = true
        refreshTimer?.invalidate()
        backgroundRefreshTimer?.invalidate()
        for source in statusSources.values {
            source.cancel()
        }
        statusSources.removeAll()
    }

    // 高频写入只提前一次刷新，事件不会一直推迟截止时间。
    private func scheduleStatus(after interval: TimeInterval) {
        let deadline = lastRefresh.addingTimeInterval(interval)
        if let timer = refreshTimer, timer.isValid, timer.fireDate <= deadline {
            return
        }
        refreshTimer?.invalidate()
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            self?.refreshStatus()
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // 监听 WAL、会话日志和父目录。文件轮换时释放旧描述符，下轮绑定新文件。
    private func updateStatusSources(_ urls: Set<URL>) {
        for url in Set(statusSources.keys).subtracting(urls) {
            statusSources.removeValue(forKey: url)?.cancel()
        }
        for url in urls where statusSources[url] == nil {
            let descriptor = open(url.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else {
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete, .revoke], queue: .main)
            source.setCancelHandler {
                close(descriptor)
            }
            source.setEventHandler { [weak self] in
                guard let self, let current = self.statusSources[url], !self.isSleeping else {
                    return
                }
                let events: DispatchSource.FileSystemEvent = current.data
                if !events.intersection([.rename, .delete, .revoke]).isEmpty {
                    self.statusSources.removeValue(forKey: url)?.cancel()
                }
                if self.isRefreshInFlight {
                    self.needsStatusRefresh = true
                } else {
                    self.scheduleStatus(after: 1)
                }
            }
            statusSources[url] = source
            source.resume()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // 隐藏桌面入口后，从 Finder 再次打开正在运行的应用可进入设置。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard displayMode == .hidden else {
            return true
        }
        openSettings()
        return false
    }

    // 状态读取忙碌时合并变更，按一秒间隔补读，不等待 Token 统计。
    private func refreshStatus() {
        guard !isSleeping else {
            return
        }
        refreshTimer?.invalidate()
        guard !isRefreshInFlight else {
            needsStatusRefresh = true
            return
        }
        lastRefresh = Date()
        isRefreshInFlight = true
        needsStatusRefresh = false
        let shouldLoadTitlePreview = !hasLoadedInitialSnapshot
        refreshQueue.async { [weak self] in
            guard let self else {
                return
            }
            if shouldLoadTitlePreview {
                let titleSnapshot = self.reader.loadTitleSnapshot()
                DispatchQueue.main.async { [weak self] in
                    self?.applyTitlePreview(snapshot: titleSnapshot)
                }
            }
            let snapshot = self.reader.loadSnapshot()
            let unreadIDs = self.officialUnreadReader.loadUnreadSessionIDs()
            let urls = self.reader.statusWatchURLs
            let active = self.reader.needsLogCatchUp || !snapshot.errors.isEmpty || snapshot.sessions.contains { $0.lifecycle == .running }
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isRefreshInFlight = false
                guard !self.isSleeping else {
                    return
                }
                self.hasLoadedInitialSnapshot = true
                self.updateStatusSources(urls)
                self.apply(snapshot: snapshot, officialUnreadSessionIDs: unreadIDs)
                self.scheduleStatus(after: active || self.needsStatusRefresh ? 1 : 5)
            }
        }
    }

    // 统计未变化时不重复映射整个任务列表。
    private func refreshTokenUsage() {
        guard !isTokenRefreshInFlight else {
            return
        }
        isTokenRefreshInFlight = true
        tokenRefreshQueue.async { [weak self] in
            guard let self else {
                return
            }
            let usage = self.tokenReader.loadTodayTokenUsage()
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isTokenRefreshInFlight = false
                guard usage.dayStart == Calendar.current.startOfDay(for: Date()), usage != self.todayTokenUsage else {
                    return
                }
                self.todayTokenUsage = usage
                if let snapshot = self.latestSnapshot {
                    _ = self.publish(snapshot: snapshot)
                }
            }
        }
    }

    // Orca 列表与已读同步使用独立队列，避免影响 Codex 状态和提醒。
    private func refreshOrcaTasks() {
        guard !isOrcaRefreshInFlight else {
            return
        }
        isOrcaRefreshInFlight = true
        orcaRefreshQueue.async { [weak self] in
            guard let cache = self?.orcaTurnCache else {
                return
            }
            let tasks = OrcaStoreReader.loadSnapshot(turnCache: cache)
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.isOrcaRefreshInFlight = false
                guard self.orcaTasks != tasks else {
                    return
                }
                self.orcaTasks = tasks
                if let snapshot = self.latestSnapshot {
                    let state = StatusMapper.map(snapshot: snapshot, todayTokenUsage: self.todayTokenUsage)
                    self.updateTaskList(state: state)
                }
            }
            self?.codexUnreadSynchronizer.synchronize(tasks.readCodexThreads)
        }
    }

    // 主线程组合最近的状态和统计快照，跨日先清空昨日 Token，避免短暂展示旧日期用量。
    private func publish(snapshot: CodexStoreSnapshot) -> NotchState {
        let dayStart = Calendar.current.startOfDay(for: Date())
        if todayTokenUsage.dayStart != dayStart {
            todayTokenUsage = .empty(dayStart: dayStart)
        }
        let state = StatusMapper.map(snapshot: snapshot, todayTokenUsage: todayTokenUsage)
        updateTaskList(state: state)
        statusBarItemController?.update(state: state)
        return state
    }

    private func updateTaskList(state: NotchState) {
        var panelState = state
        panelState.orcaTasks = orcaTasks
        notchWindowController?.update(state: panelState)
    }

    // 标题预览只刷新可见内容，完整状态到达前不发送通知或完成事件。
    private func applyTitlePreview(snapshot: CodexStoreSnapshot) {
        latestSnapshot = snapshot
        _ = publish(snapshot: snapshot)
    }

    // 状态读取完成后统一回到主线程更新窗口和通知。
    private func apply(snapshot: CodexStoreSnapshot, officialUnreadSessionIDs: Set<String>?) {
        latestSnapshot = snapshot
        let state = publish(snapshot: snapshot)
        alertNotifier.notifyIfNeeded(for: state.sessions)
        // 任务读取失败且没有会话时保留当前映射，避免短暂故障把全部蓝点误清空。
        if !snapshot.sessions.isEmpty || snapshot.errors.isEmpty {
            completionReadStore.reconcile(sessions: state.sessions, officialUnreadSessionIDs: officialUnreadSessionIDs)
            completionPopupController.showIfNeededFor(sessions: state.sessions)
        }
    }

    // 入口模式只影响桌面入口形态，不触碰会话状态、热键和通知刷新。
    private func switchDisplayMode(to mode: EntryDisplayMode) {
        guard displayMode != mode else { return }
        let previousMode = displayMode
        displayMode = mode
        applyDisplayMode(previousMode: previousMode)
    }

    // 两个入口都通过同一切换动作互相跳转，悬浮 Dashboard 的右键菜单也能正确返回刘海模式。
    private func toggleDisplayMode() {
        switch displayMode {
        case .notchCentered:
            switchDisplayMode(to: .capsule)
        case .capsule:
            switchDisplayMode(to: .notchCentered)
        case .hidden:
            return
        }
    }

    // 悬浮与隐藏模式共用无刘海入口的面板，二者互切时保留已打开的面板。
    private func applyDisplayMode(previousMode: EntryDisplayMode? = nil) {
        switch displayMode {
        case .notchCentered:
            statusBarItemController?.hideEntry()
            notchWindowController?.showCollapsed()
        case .capsule, .hidden:
            if previousMode == nil || previousMode == .notchCentered {
                notchWindowController?.hideEntry()
            }
            if displayMode == .capsule {
                statusBarItemController?.showEntry(resetPosition: true)
            } else {
                statusBarItemController?.hideEntry()
            }
        }
    }

    // 从右键菜单直接打开设置窗口，避免 accessory app 没有 Settings responder 时点击无反应。
    func openSettings() {
        notchWindowController?.dismissDashboard()
        xcodeDashboardWindowController?.hide()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController.show()
    }

    // 触发官方清除操作后继续读取真实未读状态；失败时给出可见提示。
    private func clearAllUnread() {
        guard !isClearingUnread else { return }
        isClearingUnread = true
        notchWindowController?.clearJumpError()
        jumpRouter.clearAllUnread { [weak self] result in
            guard let self else { return }
            self.isClearingUnread = false
            switch result {
            case .success:
                self.refreshStatus()
            case .failure(let error):
                self.notchWindowController?.showJumpError(error.localizedDescription)
                let alert = NSAlert()
                alert.messageText = "未能清除未读标记"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "好")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    // 将会话点击交给跳转路由，并把失败原因反馈到展开面板顶部。
    private func jump(to session: CodexSession, fromCompletionPopup: Bool = false) {
        notchWindowController?.clearJumpError()
        jumpRouter.jump(to: session, fromCompletionPopup: fromCompletionPopup) { [weak self] result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    self?.notchWindowController?.clearJumpError()
                case .failure(let error):
                    self?.notchWindowController?.showJumpError(error.localizedDescription)
                }
            }
        }
    }

}

// 右键菜单切换只影响当前运行，启动入口由宠物显示设置决定。
private enum EntryDisplayMode {
    case notchCentered
    case capsule
    case hidden
}

// 持有独立设置窗口，确保无 Dock 和菜单栏入口的 accessory app 也能从右键菜单打开设置。
private final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    init(settings: HotKeySettings, capsuleSettings: CapsuleSettings, completionPopupSettings: CompletionPopupSettings, petCatalog: CodexPetCatalog) {
        // 使用 UI 稿对应的高窄比例和沉浸式标题栏，较小屏幕仍可通过内容滚动访问全部设置。
        let contentSize = CGSize(width: 470, height: 838)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: contentSize), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Codex 悬浮助手 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0.035, green: 0.055, blue: 0.071, alpha: 1)
        window.isMovableByWindowBackground = true
        window.contentMinSize = CGSize(width: 450, height: 640)
        window.contentMaxSize = CGSize(width: 560, height: 900)
        window.isReleasedWhenClosed = false
        // 隐藏原生交通灯，由内容视图中的自定义按钮提供同等窗口操作。
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = NSHostingView(rootView: SettingsView(settings: settings, capsuleSettings: capsuleSettings, completionPopupSettings: completionPopupSettings, petCatalog: petCatalog))
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    // 每次打开都置顶并聚焦，避免窗口已经存在但藏在其他应用后面。
    func show() {
        guard let window else { return }
        if !window.isVisible {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }
}
