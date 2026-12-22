import AppKit
import Combine
import CoreText
import SwiftUI

// 管理可拖动悬浮球入口；它不使用 NSStatusItem，也不保存用户拖动位置。
final class StatusBarItemController: NSObject {
    private let window: NSWindow
    private let pillView: StatusPillView
    private let onActivate: (CGRect) -> Void
    private let onOpenSettings: () -> Void
    private let onQuit: () -> Void
    private let onToggleMode: () -> Void
    private let capsuleSettings: CapsuleSettings
    private let petCatalog: CodexPetCatalog
    // 角标复用官方未读集合，摘要只展示当前面板中的任务。
    private let completionReadStore = CompletionReadStore.shared
    private var completionReadObserver: AnyCancellable?
    private var taskSummaryHostingView: NSHostingView<PetTaskSummaryView>?
    private var isTaskSummarySuppressed = false
    private lazy var taskSummaryPanel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        return panel
    }()
    private var pet: CodexPet
    private var petTheme: CodexPetTheme?
    private var state: NotchState
    private var animationTimer: Timer?
    private var carouselTimer: Timer?
    private let memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private var capsuleSettingsObserver: NSObjectProtocol?
    private var petCatalogObserver: NSObjectProtocol?
    private var displayedPose: CodexPetPose?
    private var interactionPose: CodexPetPose?
    private var dragPose: CodexPetPose = .runningRight
    private var lookDirection: Int?
    private var animationFrameIndex = 0
    private var carouselIndex = 0
    private var isEntryVisible = false
    private var isHovered = false
    private var hasPositionedForCurrentShow = false
    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?
    private var didDrag = false
    private let dragThreshold: CGFloat = 3
    private var pillSize: CGSize

    init(initialState: NotchState, capsuleSettings: CapsuleSettings, petCatalog: CodexPetCatalog, onActivate: @escaping (CGRect) -> Void, onOpenSettings: @escaping () -> Void, onQuit: @escaping () -> Void, onToggleMode: @escaping () -> Void) {
        let initialPillSize = StatusPillView.windowSize(for: capsuleSettings.size.dimensions)
        let initialPetSelection = petCatalog.renderingSelection()
        self.state = initialState
        self.onActivate = onActivate
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        self.onToggleMode = onToggleMode
        self.capsuleSettings = capsuleSettings
        self.petCatalog = petCatalog
        self.pet = initialPetSelection.pet
        self.petTheme = initialPetSelection.theme
        self.pillSize = initialPillSize
        self.pillView = StatusPillView(frame: CGRect(origin: .zero, size: initialPillSize))
        self.window = NSWindow(contentRect: CGRect(origin: .zero, size: initialPillSize), styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        configureWindow()
        configurePillView()
        configureCapsuleSettingsObserver()
        configurePetCatalogObserver()
        configureCompletionReadObserver()
        memoryPressure.setEventHandler { [weak self] in
            self?.pet.releaseCachedFrames()
        }
        memoryPressure.resume()
        update(state: initialState)
    }

    // Dashboard 控制器只用这个窗口排除宠物自身点击，不读取其位置做面板定位。
    var entryWindow: NSWindow { window }

    deinit {
        memoryPressure.cancel()
        animationTimer?.invalidate()
        carouselTimer?.invalidate()
        if let capsuleSettingsObserver {
            NotificationCenter.default.removeObserver(capsuleSettingsObserver)
        }
        if let petCatalogObserver {
            NotificationCenter.default.removeObserver(petCatalogObserver)
        }
    }

    // 刷新宠物后台状态；交互动作完成后会自然恢复到这里的最新状态。
    func update(state: NotchState) {
        // Token 变化不影响悬浮球；已读标记由独立观察者更新。
        guard state.sessions != self.state.sessions || state.errorMessage != self.state.errorMessage else {
            return
        }
        self.state = state
        configureCarouselTimer()
        refreshTaskSummary()
        normalizeCarouselIndex()
        refreshPetAnimation()
        guard isEntryVisible else { return }
        window.displayIfNeeded()
    }

    // 显示悬浮球入口；进入悬浮模式时强制回到默认位置。
    func showEntry(resetPosition: Bool = false) {
        isEntryVisible = true
        configureCarouselTimer()
        if resetPosition || !hasPositionedForCurrentShow {
            positionWindowAtDefault()
            hasPositionedForCurrentShow = true
        }
        refreshPetAnimation()
        window.orderFrontRegardless()
        refreshTaskSummary()
    }

    // 隐藏悬浮球入口，同时清理未完成的拖动状态。
    func hideEntry() {
        isEntryVisible = false
        configureCarouselTimer()
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
        didDrag = false
        isHovered = false
        isTaskSummarySuppressed = false
        taskSummaryPanel.orderOut(nil)
        lookDirection = nil
        interactionPose = nil
        displayedPose = nil
        stopPetAnimation()
        pillView.isHighlighted = false
        pillView.needsDisplay = true
        window.orderOut(nil)
    }

    // 宠物入口窗口保持透明背景，不额外绘制底色、光环或系统阴影。
    private func configureWindow() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.contentView = pillView
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
    }

    // 悬浮球区分点击、拖动和右键菜单；只有普通点击才展开面板。
    private func configurePillView() {
        // 整个入口作为同一个按钮暴露数量，角标不创建独立点击目标。
        pillView.setAccessibilityElement(true)
        pillView.setAccessibilityRole(.button)
        pillView.onMouseDown = { [weak self] event in self?.beginDrag(with: event) }
        pillView.onMouseDragged = { [weak self] event in self?.continueDrag(with: event) }
        pillView.onMouseUp = { [weak self] event in self?.endDrag(with: event) }
        pillView.onRightClick = { [weak self] event in self?.showContextMenu(with: event) }
        pillView.onMouseEntered = { [weak self] event in self?.mouseEntered(with: event) }
        pillView.onMouseMoved = { [weak self] event in self?.mouseMoved(with: event) }
        pillView.onMouseExited = { [weak self] event in self?.mouseExited(with: event) }
        pillView.onScrollWheel = { [weak self] event in self?.resizePet(with: event) }
    }

    // 监听设置页尺寸变更，保持悬浮球窗口和展开面板锚点同步更新。
    private func configureCapsuleSettingsObserver() {
        capsuleSettingsObserver = NotificationCenter.default.addObserver(forName: CapsuleSettings.changedNotification, object: capsuleSettings, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.applyCapsuleSize(self.capsuleSettings.size)
        }
    }

    // 宠物选择或目录扫描变化后替换渲染资源，并从当前有效动作的首帧重新播放。
    private func configurePetCatalogObserver() {
        petCatalogObserver = NotificationCenter.default.addObserver(forName: CodexPetCatalog.changedNotification, object: petCatalog, queue: .main) { [weak self] _ in
            guard let self else { return }
            let selection = self.petCatalog.renderingSelection()
            self.pet.releaseCachedFrames()
            self.pet = selection.pet
            self.petTheme = selection.theme
            self.displayedPose = nil
            self.animationFrameIndex = 0
            self.refreshPetAnimation()
        }
    }

    // Published 在赋值前发送事件，切到主队列后读取已更新的官方未读状态。
    private func configureCompletionReadObserver() {
        completionReadObserver = completionReadStore.$unreadSessionIDs.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refreshTaskSummary()
        }
    }

    // 计数和摘要共享最近 15 条主任务，运行态排除等待处理和停滞任务。
    private func refreshTaskSummary() {
        let sessions = state.sessions.prefix(15).sorted { $0.updatedAt > $1.updatedAt }
        let runningSessions = sessions.filter { $0.lifecycle == .running && $0.attention == nil }
        let unreadSessions = sessions.filter { completionReadStore.isUnread($0) }
        pillView.runningTaskCount = runningSessions.count
        pillView.unreadTaskCount = unreadSessions.count
        pillView.setAccessibilityLabel("Codex 宠物，运行中 \(runningSessions.count) 个，待查看 \(unreadSessions.count) 个")
        pillView.toolTip = pillView.hasTaskBadges ? nil : tooltipText
        guard isEntryVisible, isHovered, !isTaskSummarySuppressed, dragStartMouseLocation == nil, pillView.hasTaskBadges else {
            taskSummaryPanel.orderOut(nil)
            return
        }
        let summaryView = PetTaskSummaryView(runningSessions: runningSessions, unreadSessions: unreadSessions)
        if let taskSummaryHostingView {
            taskSummaryHostingView.rootView = summaryView
        } else {
            let hostingView = PetTaskSummaryHostingView(rootView: summaryView)
            taskSummaryHostingView = hostingView
            taskSummaryPanel.contentView = hostingView
        }
        guard let taskSummaryHostingView else {
            return
        }
        taskSummaryHostingView.layoutSubtreeIfNeeded()
        let size = taskSummaryHostingView.fittingSize
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        var x = window.frame.maxX + 8
        if x + size.width > visibleFrame.maxX - 8 {
            x = window.frame.minX - size.width - 8
        }
        x = min(max(x, visibleFrame.minX + 8), visibleFrame.maxX - size.width - 8)
        let y = min(max(window.frame.maxY - size.height, visibleFrame.minY + 8), visibleFrame.maxY - size.height - 8)
        taskSummaryPanel.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: true)
        taskSummaryPanel.orderFrontRegardless()
    }

    // 多个红黄灯会话时轮播 tooltip 目标，胶囊文字保持短小不挤占视觉空间。
    private func configureCarouselTimer() {
        guard isEntryVisible, carouselSessions.count > 1 else {
            carouselTimer?.invalidate()
            carouselTimer = nil
            return
        }
        guard carouselTimer == nil else {
            return
        }
        carouselTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.carouselSessions.count > 1 else { return }
            self.carouselIndex = (self.carouselIndex + 1) % self.carouselSessions.count
            self.pillView.toolTip = self.pillView.hasTaskBadges ? nil : self.tooltipText
        }
    }

    // 隐藏入口时停止宠物逐帧计时器。
    private func stopPetAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    // 按交互优先级选择动作；后台繁忙状态优先于仅用于空闲时的鼠标观察方向。
    private var effectivePose: CodexPetPose {
        if didDrag { return dragPose }
        if let interactionPose { return interactionPose }
        let statusPose = basePose
        if statusPose != .idle { return statusPose }
        if let lookDirection { return .look(lookDirection) }
        return .idle
    }

    // 将现有红黄绿状态细分为 v2 的失败、等待、运行和空闲四种后台动作。
    private var basePose: CodexPetPose {
        if (state.errorMessage != nil && state.sessions.isEmpty) || state.sessions.contains(where: { $0.status == .red && $0.attention == nil }) { return .failed }
        if state.sessions.contains(where: { $0.attention == .waitingInput || $0.attention == .stalled }) { return .waiting }
        if state.sessions.contains(where: { $0.lifecycle == .running }) { return .running }
        return .idle
    }

    // 动作改变时从首帧开始；同一动作只更新 tooltip，不制造第二个计时器。
    private func refreshPetAnimation() {
        guard isEntryVisible else {
            stopPetAnimation()
            pillView.toolTip = pillView.hasTaskBadges ? nil : tooltipText
            return
        }
        let nextPose = effectivePose
        if displayedPose != nextPose {
            displayedPose = nextPose
            animationFrameIndex = 0
            renderPetFrameAndScheduleNext()
            return
        }
        pillView.toolTip = pillView.hasTaskBadges ? nil : tooltipText
    }

    // 根据每帧时长使用 common mode 单次调度，保证拖动和菜单跟踪期间动画仍可刷新。
    private func renderPetFrameAndScheduleNext() {
        stopPetAnimation()
        guard isEntryVisible, let displayedPose else { return }
        let frames = frames(for: displayedPose)
        animationFrameIndex = min(animationFrameIndex, frames.count - 1)
        pillView.image = frames[animationFrameIndex]
        pillView.toolTip = pillView.hasTaskBadges ? nil : tooltipText
        guard frames.count > 1 else { return }
        let durations = displayedPose.frameDurations
        let duration = durations[min(animationFrameIndex, durations.count - 1)]
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in self?.advancePetFrame() }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // 循环动作回到首帧；挥手和跳跃只播一轮，然后恢复最新有效动作。
    private func advancePetFrame() {
        guard let displayedPose else { return }
        let frames = frames(for: displayedPose)
        if animationFrameIndex + 1 < frames.count {
            animationFrameIndex += 1
            renderPetFrameAndScheduleNext()
            return
        }
        if displayedPose.isOneShot, interactionPose == displayedPose {
            interactionPose = nil
            self.displayedPose = nil
            refreshPetAnimation()
            return
        }
        animationFrameIndex = 0
        renderPetFrameAndScheduleNext()
    }

    // 外部宠物直接使用自身完整 v2 图集，只有内置 Trump 才叠加主题资源。
    private func frames(for pose: CodexPetPose) -> [NSImage] {
        guard let petTheme else { return pet.frames(for: pose) }
        return pet.frames(for: pose, theme: petTheme)
    }

    // 启动一次性交互动作，并覆盖尚未完成的上一次一次性动作。
    private func beginOneShot(_ pose: CodexPetPose) {
        interactionPose = pose
        displayedPose = nil
        refreshPetAnimation()
    }

    // 尺寸切换时围绕当前中心缩放，避免设置页操作让胶囊突然跳到别处。
    private func applyCapsuleSize(_ size: CapsuleSize) {
        let oldFrame = window.frame
        pillSize = StatusPillView.windowSize(for: size.dimensions)
        pillView.frame = CGRect(origin: .zero, size: pillSize)
        let origin = isEntryVisible ? CGPoint(x: oldFrame.midX - pillSize.width / 2, y: oldFrame.midY - pillSize.height / 2) : oldFrame.origin
        window.setFrame(CGRect(origin: origin, size: pillSize), display: true)
        guard isEntryVisible else { return }
        window.orderFrontRegardless()
        refreshTaskSummary()
    }

    // 滚轮在现有三档尺寸间切换，并复用设置对象保存用户选择。
    private func resizePet(with event: NSEvent) {
        guard event.scrollingDeltaY != 0, let currentIndex = CapsuleSize.allCases.firstIndex(of: capsuleSettings.size) else { return }
        let step = event.scrollingDeltaY > 0 ? 1 : -1
        let targetIndex = min(max(currentIndex + step, CapsuleSize.allCases.startIndex), CapsuleSize.allCases.index(before: CapsuleSize.allCases.endIndex))
        capsuleSettings.select(size: CapsuleSize.allCases[targetIndex])
    }

    // 默认位置放在主屏顶部可见区域，后续完全交给用户拖动。
    private func positionWindowAtDefault() {
        guard let screen = NSScreen.main else { return }
        pillView.frame = CGRect(origin: .zero, size: pillSize)
        let visibleFrame = screen.visibleFrame
        let origin = CGPoint(x: visibleFrame.midX - pillView.petBounds.width / 2, y: visibleFrame.maxY - pillSize.height - 6)
        window.setFrame(CGRect(origin: origin, size: pillSize), display: true)
    }

    // 记录按下时的全局坐标和窗口原点，后续用全局坐标差值移动窗口。
    private func beginDrag(with event: NSEvent) {
        // 点击或拖动开始后收起摘要，直到鼠标重新进入入口再展示。
        isTaskSummarySuppressed = true
        taskSummaryPanel.orderOut(nil)
        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
        didDrag = false
        pillView.isHighlighted = true
        pillView.needsDisplay = true
    }

    // 鼠标移动超过阈值后才判定为拖动，避免普通点击轻微抖动误触。
    private func continueDrag(with event: NSEvent) {
        guard let dragStartMouseLocation, let dragStartWindowOrigin else { return }
        let currentLocation = NSEvent.mouseLocation
        let delta = CGSize(width: currentLocation.x - dragStartMouseLocation.x, height: currentLocation.y - dragStartMouseLocation.y)
        if !didDrag, hypot(delta.width, delta.height) > dragThreshold {
            didDrag = true
            interactionPose = nil
            displayedPose = nil
        }
        guard didDrag else { return }
        if abs(delta.width) > dragThreshold / 2 { dragPose = delta.width < 0 ? .runningLeft : .runningRight }
        refreshPetAnimation()
        window.setFrameOrigin(CGPoint(x: dragStartWindowOrigin.x + delta.width, y: dragStartWindowOrigin.y + delta.height))
    }

    // 松手时根据拖动判定决定是展开面板还是只结束拖动。
    private func endDrag(with event: NSEvent) {
        let shouldActivate = !didDrag
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
        didDrag = false
        pillView.isHighlighted = false
        pillView.needsDisplay = true
        displayedPose = nil
        if !shouldActivate {
            refreshPetAnimation()
            return
        }
        beginOneShot(.jumping)
        onActivate(window.frame)
    }

    // 右键菜单显示期间循环 review，菜单关闭后恢复最新后台或观察动作。
    private func showContextMenu(with event: NSEvent) {
        // 右键菜单期间不叠加悬停摘要。
        isTaskSummarySuppressed = true
        taskSummaryPanel.orderOut(nil)
        pillView.isHighlighted = false
        pillView.needsDisplay = true
        interactionPose = .review
        displayedPose = nil
        refreshPetAnimation()
        rebuildPetMenu()
        NSMenu.popUpContextMenu(contextMenu, with: event, for: pillView)
        if interactionPose == .review { interactionPose = nil }
        displayedPose = nil
        refreshPetAnimation()
    }

    // 鼠标进入先完整播放一轮挥手，期间仍记录后续观察方向。
    private func mouseEntered(with event: NSEvent) {
        isHovered = true
        isTaskSummarySuppressed = false
        updateLookDirection(with: event)
        beginOneShot(.waving)
        refreshTaskSummary()
    }

    // 空闲悬停时将 AppKit 向上的坐标系量化为从正上方开始顺时针的 16 个方向。
    private func mouseMoved(with event: NSEvent) {
        guard isHovered else { return }
        updateLookDirection(with: event)
        refreshPetAnimation()
    }

    // 鼠标移出只清除观察方向；已经开始的一次性动作仍会正常播完。
    private func mouseExited(with event: NSEvent) {
        isHovered = false
        isTaskSummarySuppressed = false
        taskSummaryPanel.orderOut(nil)
        lookDirection = nil
        refreshPetAnimation()
    }

    // 中心死区使用 idle，外围按每 22.5° 就近取一个方向格。
    private func updateLookDirection(with event: NSEvent) {
        let point = pillView.convert(event.locationInWindow, from: nil)
        let dx = point.x - pillView.petBounds.midX
        let dy = point.y - pillView.petBounds.midY
        let deadZone = min(pillView.petBounds.width, pillView.petBounds.height) * 0.12
        guard hypot(dx, dy) >= deadZone else {
            lookDirection = nil
            return
        }
        let clockwiseDegrees = atan2(dx, dy) * 180 / .pi
        let normalizedDegrees = clockwiseDegrees < 0 ? clockwiseDegrees + 360 : clockwiseDegrees
        lookDirection = Int((normalizedDegrees / 22.5).rounded()) % 16
    }

    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        let switchItem = NSMenuItem(title: "切换到刘海居中模式", action: #selector(handleToggleMode), keyEquivalent: "")
        switchItem.target = self
        let petItem = NSMenuItem(title: "宠物", action: nil, keyEquivalent: "")
        petItem.submenu = NSMenu(title: "宠物")
        let settingsItem = NSMenuItem(title: "设置...", action: #selector(handleOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        let quitItem = NSMenuItem(title: "退出 Codex 悬浮助手", action: #selector(handleQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(switchItem)
        menu.addItem(.separator())
        menu.addItem(petItem)
        menu.addItem(.separator())
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        return menu
    }()

    // 菜单弹出前使用目录模型重建选项，确保设置页和右键菜单顺序、名称及勾选状态一致。
    private func rebuildPetMenu() {
        guard let petMenu = contextMenu.items.first(where: { $0.title == "宠物" })?.submenu else { return }
        petMenu.removeAllItems()
        for option in petCatalog.options {
            let item = NSMenuItem(title: option.displayName, action: #selector(handleSelectPet(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.id
            item.state = option.id == petCatalog.selectedOptionID ? .on : .off
            petMenu.addItem(item)
        }
    }

    // 右键菜单只提交稳定选项 ID，实际持久化和渲染刷新统一由目录模型处理。
    @objc private func handleSelectPet(_ sender: NSMenuItem) {
        guard let optionID = sender.representedObject as? String else { return }
        petCatalog.select(optionID: optionID)
    }

    @objc private func handleToggleMode() {
        onToggleMode()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleQuit() {
        onQuit()
    }

    private var carouselSessions: [CodexSession] {
        let activeSessions = state.sessions.filter { $0.lifecycle == .running || $0.lifecycle == .waitingInput || $0.lifecycle == .failed }
        return activeSessions.isEmpty ? Array(state.sessions.prefix(1)) : activeSessions
    }

    private var currentSession: CodexSession? {
        guard !carouselSessions.isEmpty else { return nil }
        return carouselSessions[carouselIndex % carouselSessions.count]
    }

    private var progressText: String {
        let total = state.sessions.count
        guard total > 0 else { return "0/0" }
        let completed = state.sessions.filter(\.isCompleted).count
        return "\(completed)/\(total)"
    }

    private var tooltipText: String {
        guard let currentSession else { return state.errorMessage == nil ? "Codex：暂无会话" : "Codex：读取错误" }
        return "\(statusText(for: currentSession)) · \(currentSession.displayTitle) · \(currentSession.activityText) · \(progressText)"
    }

    private func normalizeCarouselIndex() {
        let total = carouselSessions.count
        guard total > 0 else {
            carouselIndex = 0
            return
        }
        carouselIndex = carouselIndex % total
    }

    // 宠物提示与列表共享生命周期文案，未知或已停止不会显示为完成。
    private func statusText(for session: CodexSession) -> String { session.statusLabel }
}

// 浮签圆角外保持透明，避免 NSHostingView 在面板角落绘制不透明底色。
private final class PetTaskSummaryHostingView: NSHostingView<PetTaskSummaryView> {
    override var isOpaque: Bool { false }
}

// 宠物入口绘制透明 v2 帧，并负责发送点击、拖动、右键和悬停事件。
private final class StatusPillView: NSControl {
    var image: NSImage? { didSet { if oldValue !== image { needsDisplay = true } } }
    // 数量变化只重绘角标，不影响现有宠物动画或鼠标事件。
    var runningTaskCount = 0 {
        didSet {
            if oldValue != runningTaskCount {
                needsDisplay = true
            }
        }
    }
    var unreadTaskCount = 0 {
        didSet {
            if oldValue != unreadTaskCount {
                needsDisplay = true
            }
        }
    }
    // 角标及其预留区域统一放大 1.6 倍，宠物原始尺寸保持不变。
    private static let taskBadgeScale: CGFloat = 1.6
    private static let badgeAreaWidth: CGFloat = 36 * taskBadgeScale
    var hasTaskBadges: Bool { runningTaskCount > 0 || unreadTaskCount > 0 }

    // 独立预留右侧角标区域，三档宠物都保持原来的图像尺寸。
    static func windowSize(for petSize: CGSize) -> CGSize {
        CGSize(width: petSize.width + badgeAreaWidth, height: petSize.height)
    }

    var petBounds: CGRect {
        CGRect(x: 0, y: 0, width: bounds.width - Self.badgeAreaWidth, height: bounds.height)
    }
    var onMouseDown: ((NSEvent) -> Void)?
    var onMouseDragged: ((NSEvent) -> Void)?
    var onMouseUp: ((NSEvent) -> Void)?
    var onRightClick: ((NSEvent) -> Void)?
    var onMouseEntered: ((NSEvent) -> Void)?
    var onMouseMoved: ((NSEvent) -> Void)?
    var onMouseExited: ((NSEvent) -> Void)?
    var onScrollWheel: ((NSEvent) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    // 跟踪区域随三档尺寸自动更新，并在非活跃窗口中继续接收悬停事件。
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect]
        let trackingArea = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(trackingArea)
        hoverTrackingArea = trackingArea
    }

    // 将悬停事件交给控制器决定挥手和观察方向。
    override func mouseEntered(with event: NSEvent) {
        onMouseEntered?(event)
    }

    override func mouseMoved(with event: NSEvent) {
        onMouseMoved?(event)
    }

    override func mouseExited(with event: NSEvent) {
        onMouseExited?(event)
    }

    // 将滚轮缩放交给控制器，以便窗口尺寸和持久化设置保持同步。
    override func scrollWheel(with event: NSEvent) {
        onScrollWheel?(event)
    }

    // 左键按下只记录状态，真正点击动作在 mouseUp 中按拖动阈值判断。
    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }

    // 拖动过程交给控制器按全局坐标移动窗口。
    override func mouseDragged(with event: NSEvent) {
        onMouseDragged?(event)
    }

    // 松手后由控制器决定触发展开还是结束拖动。
    override func mouseUp(with event: NSEvent) {
        onMouseUp?(event)
    }

    // 右键只弹菜单，不触发拖动和展开。
    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }

    // 图片等比缩放并贴底显示，不绘制圆形底、光环或独立状态点。
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        let targetBounds = petBounds.insetBy(dx: 2, dy: 2)
        let scale = min(targetBounds.width / image.size.width, targetBounds.height / image.size.height)
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let targetRect = NSRect(x: targetBounds.midX - targetSize.width / 2, y: targetBounds.minY, width: targetSize.width, height: targetSize.height)
        image.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: isHighlighted ? 0.78 : 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        drawTaskBadges()
    }

    // 零值不绘制；只有一类任务时统一贴到右上角，不留下空行。
    private func drawTaskBadges() {
        let scale = Self.taskBadgeScale
        var y = bounds.maxY - 22 * scale
        if runningTaskCount > 0 {
            drawTaskBadge(count: runningTaskCount, symbol: "play.fill", color: NSColor(calibratedRed: 0.79, green: 0.48, blue: 0.08, alpha: 1), y: y)
            y -= 24 * scale
        }
        if unreadTaskCount > 0 {
            drawTaskBadge(count: unreadTaskCount, symbol: "tray.fill", color: NSColor(calibratedRed: 0.035, green: 0.424, blue: 0.839, alpha: 1), y: y)
        }
    }

    // 图标与数字直接绘制在同一控件上，点击和拖动自然沿用宠物入口行为。
    private func drawTaskBadge(count: Int, symbol: String, color: NSColor, y: CGFloat) {
        let scale = Self.taskBadgeScale
        let rect = CGRect(x: petBounds.maxX + 2 * scale, y: y, width: 32 * scale, height: 20 * scale)
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10 * scale, yRadius: 10 * scale).fill()
        let configuration = NSImage.SymbolConfiguration(pointSize: 10 * scale, weight: .semibold).applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        let iconBounds = icon?.alignmentRect ?? .zero
        let iconScale = 10 * scale / max(1, max(iconBounds.width, iconBounds.height))
        let iconWidth = iconBounds.width * iconScale
        let spacing: CGFloat = iconWidth > 0 ? 3 * scale : 0

        // 用可见字形和符号轮廓计算整组中心，避免画布留白和数字位数改变对齐。
        let text = NSAttributedString(string: String(count), attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .semibold), NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.white.cgColor])
        let line = CTLineCreateWithAttributedString(text)
        let textBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let contentX = rect.midX - (iconWidth + spacing + textBounds.width) / 2
        if let icon {
            let iconRect = CGRect(x: contentX - iconBounds.minX * iconScale, y: rect.midY - iconBounds.midY * iconScale, width: icon.size.width * iconScale, height: icon.size.height * iconScale)
            icon.draw(in: iconRect)
        }
        guard let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: contentX + iconWidth + spacing - textBounds.minX, y: rect.midY - textBounds.midY)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
