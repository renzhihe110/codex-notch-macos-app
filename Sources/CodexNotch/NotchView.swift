import AppKit
import Combine
import SwiftUI

// 驱动刘海视图的轻量状态，便于 AppKit 窗口控制器同步展开尺寸。
final class NotchViewModel: ObservableObject {
    @Published var state: NotchState
    @Published var isExpanded: Bool
    @Published var isWindowVisible = false
    // 展开来源决定面板顶角：胶囊入口用圆顶，刘海入口用平顶。
    @Published var isPresentedFromCapsule: Bool
    @Published var jumpError: String?
    @Published var collapsedHeight: CGFloat
    @Published var expandedScale: CGFloat
    @Published var selectedSessionIndex: Int
    @Published var isPinned: Bool

    // 键盘导航和三种列表布局读取同一份可见会话。
    var visibleSessions: [CodexSession] {
        let limit = isPresentedFromCapsule ? NotchState.floatingSessionLimit : NotchWindowMetrics.visibleSessionLimit
        return Array(state.listSessions.prefix(limit))
    }

    var selectedSession: CodexSession? {
        let sessions = visibleSessions
        guard sessions.indices.contains(selectedSessionIndex) else {
            return nil
        }
        return sessions[selectedSessionIndex]
    }

    init(state: NotchState, isExpanded: Bool = false, collapsedHeight: CGFloat = NotchWindowMetrics.defaultCollapsedHeight) {
        self.state = state
        self.isExpanded = isExpanded
        self.isPresentedFromCapsule = false
        self.collapsedHeight = collapsedHeight
        self.expandedScale = 1
        self.selectedSessionIndex = 0
        self.isPinned = false
    }
}

// 展示桌面顶部刘海和展开后的多会话列表。
struct NotchView: View {
    @ObservedObject var model: NotchViewModel
    // 由窗口注入展示偏好，独立详细面板不会跟随原窗口切换成小窗。
    @ObservedObject var floatingDashboardSettings: FloatingDashboardSettings
    let onSelectSession: (CodexSession) -> Void
    let onOpenSettings: () -> Void
    // 通过 Codex 官方操作统一清除全部聊天的未读标记。
    let onClearAllUnread: () -> Void
    let onQuit: () -> Void
    let onToggleMode: () -> Void
    let onTogglePin: () -> Void
    // 原窗口切换大小模式，快捷键详细面板通过回调交还原小窗。
    let onToggleCompactMode: () -> Void
    let onClose: () -> Void
    // 监听共享字体偏好，确保刘海和悬浮面板会即时应用新字体。
    @ObservedObject private var fontSettings = FontSettings.shared
    // 监听项目目录颜色偏好，用户选色后立即刷新悬浮任务行。
    @ObservedObject private var directoryColorSettings = DirectoryColorSettings.shared
    // 监听运行态粒子偏好，设置页切换后立即刷新可见任务卡。
    @ObservedObject private var particleEffectSettings = ParticleEffectSettings.shared
    @ObservedObject private var capsuleSettings = CapsuleSettings.shared
    // 监听 Codex 官方待查看状态，主窗口查看任务后自动恢复绿色已完成胶囊。
    @ObservedObject private var completionReadStore = CompletionReadStore.shared
    @State private var collapsedCarouselIndex = 0
    // 大小窗各自记录悬浮按钮，统一热区尺寸同时用于标题栏高度，避免命中区域被裁切。
    @State private var hoveredFloatingHeaderButton: String?
    private let floatingHeaderHitSize: CGFloat = 40
    // 缓存系统应用图标，任务列表刷新时复用同一份图片。
    private static let chatGPTTaskIcon = taskApplicationIcon(
        preferredURL: URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true),
        bundleIdentifiers: ["com.openai.chat", "com.openai.codex"]
    )
    private static let orcaTaskIcon = (OrcaChatNavigator.runningApplication()?.bundleURL ?? OrcaCLI.installedApplicationURL)
        .map { NSWorkspace.shared.icon(forFile: $0.path) }
    // 展开态布局常量放在 NotchWindowMetrics，确保视图和窗口按同一尺寸模型收缩。
    // 收起态轮播红黄灯会话，避免多个任务时只看到最新一条。
    private let collapsedCarouselTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            // 收起后隐藏的入口不创建状态灯动画，钉住的面板保留滚动位置。
            if !model.isWindowVisible && !model.isExpanded {
                EmptyView()
            } else if model.isExpanded && model.isPresentedFromCapsule {
                floatingDashboard
            } else {
                notchBody
            }
        }
        .foregroundStyle(.white)
        .font(fontSettings.font(size: 13))
        // 根视图使用矩形命中区域，保证无边框 Dashboard 内部都能可靠接收事件。
        .contentShape(Rectangle())
        .contextMenu {
            Button(model.isPresentedFromCapsule ? "切换到刘海居中模式" : "切换到悬浮模式") {
                onToggleMode()
            }
            .disabled(!capsuleSettings.isPetVisible)
            Divider()
            Button("设置...") {
                onOpenSettings()
            }
            Divider()
            Button("退出 Codex 悬浮助手") {
                onQuit()
            }
        }
        .background {
            if model.isWindowVisible && !model.isExpanded && collapsedCarouselSessions.count > 1 {
                Color.clear.onReceive(collapsedCarouselTimer) { _ in
                    advanceCollapsedCarousel()
                }
            }
        }
        .onChange(of: model.state.sessions) { _ in
            normalizeCollapsedCarouselIndex()
        }
    }

    // 刘海和热键入口继续使用原布局，悬浮模式改造不会进入这条路径。
    private var notchBody: some View {
        VStack(spacing: 0) {
            notchHeader
            if model.isExpanded {
                expandedList
            }
        }
        .padding(.horizontal, model.isExpanded ? NotchWindowMetrics.expandedHorizontalInset * expandedContentScale : 0)
        .padding(.bottom, model.isExpanded ? NotchWindowMetrics.expandedBottomInset * expandedContentScale : 0)
        .frame(width: viewSize.width, height: viewSize.height, alignment: .top)
        .clipped()
        .background(notchBackground.fill(Color.black.opacity(0.94)))
        .overlay(notchBackground.stroke(Color.white.opacity(model.isExpanded ? 0.10 : 0.04), lineWidth: 1))
    }

    // 胶囊模式展开为完整圆角浮层；刘海模式继续方形顶部贴合菜单栏。
    private var notchBackground: NotchBackgroundShape {
        NotchBackgroundShape(topRadius: model.isExpanded && model.isPresentedFromCapsule ? 18 : 0, bottomRadius: model.isExpanded ? 18 : 12)
    }

    // 根视图尺寸和 AppKit 窗口尺寸保持一致，避免 NSHostingView 用内容理想尺寸反向撑大窗口。
    private var viewSize: CGSize {
        if model.isExpanded && model.isPresentedFromCapsule { return floatingDashboardSettings.size }
        return model.isExpanded ? NotchWindowMetrics.expandedSize(for: model.state, collapsedHeight: model.collapsedHeight, hasJumpError: model.jumpError != nil, scale: model.expandedScale) : CGSize(width: NotchWindowMetrics.collapsedWidth, height: model.collapsedHeight)
    }

    // 热键大窗口按 expandedScale 放大展开态内容，普通展开保持 1 倍。
    private var expandedContentScale: CGFloat {
        model.isExpanded ? model.expandedScale : 1
    }

    // 悬浮模式按用户保存的尺寸显示单列 Dashboard，不再绘制宠物和面板之间的连接段。
    private var floatingDashboard: some View {
        Group {
            if floatingDashboardSettings.isCompact {
                compactFloatingCard
            } else {
                floatingCard
            }
        }
        .frame(width: floatingDashboardSettings.size.width, height: floatingDashboardSettings.size.height)
    }

    // 精简小窗保留标题栏、两行任务和原有运行动画，不显示汇总、Token 或底部入口。
    private var compactFloatingCard: some View {
        VStack(spacing: 0) {
            compactFloatingHeader
                .frame(height: floatingHeaderHitSize)
                // 左侧与任务卡外边框对齐，右侧按钮继续保留原有间距。
                .padding(.leading, 6)
                .padding(.trailing, 8)
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)
                .padding(.horizontal, 8)
            // 任务卡左右外侧各留 6pt，与卡片行间距一致，边框不再紧贴窗口。
            compactFloatingTaskList
                .padding(.horizontal, 6)
        }
        .padding(.top, 4)
        .padding(.bottom, 6)
        .frame(width: floatingDashboardSettings.size.width, height: floatingDashboardSettings.size.height)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.035, green: 0.043, blue: 0.051)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.28), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // 小窗只显示恢复、图钉和关闭按钮，设置继续通过原有右键菜单打开。
    private var compactFloatingHeader: some View {
        HStack(spacing: 5) {
            // 标识按自然宽度布局，避免宽图标在固定 20pt 容器内向左溢出。
            floatingAssistantIcon
                .font(fontSettings.font(size: 18, weight: .semibold))
                .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 1.0))
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 20, alignment: .leading)
            Text("Codex 悬浮助手")
                .font(fontSettings.font(size: 14, weight: .semibold))
                .lineLimit(1)
            if let error = model.jumpError ?? model.state.errorMessage {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(fontSettings.font(size: 10))
                    .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.58))
                    .help(error)
            }
            Spacer(minLength: 0)
            // 放大热区后移除工具按钮间的额外空隙，保留小窗标题空间。
            HStack(spacing: 0) {
                floatingHeaderButton(systemName: "arrow.up.left.and.arrow.down.right", help: "恢复完整窗口", size: 22, action: onToggleCompactMode)
                floatingHeaderButton(systemName: model.isPinned ? "pin.fill" : "pin", help: model.isPinned ? "取消常驻" : "常驻面板", isActive: model.isPinned, size: 22, action: onTogglePin)
                floatingHeaderButton(systemName: "xmark", help: "关闭面板", size: 22, action: onClose)
            }
        }
    }

    // 保持最近活动顺序和现有读取上限，超过约四条时在小窗内部滚动。
    private var compactFloatingTaskList: some View {
        Group {
            if model.visibleSessions.isEmpty {
                Text("暂无任务")
                    .font(fontSettings.font(size: 14))
                    .foregroundStyle(.white.opacity(0.40))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // 与主窗口保持相同的卡片间距，避免相邻圆角边框连在一起。
                        LazyVStack(spacing: 6) {
                            ForEach(model.visibleSessions) { session in
                                compactFloatingTaskRow(session)
                                    .id(session.id)
                            }
                        }
                    }
                    // never 覆盖 macOS 鼠标输入时的显示策略，仅隐藏外观，不禁用滚动。
                    .scrollIndicators(.never)
                    .onAppear {
                        scrollSelection(using: proxy)
                    }
                    .onChange(of: model.selectedSessionIndex) { _ in
                        scrollSelection(using: proxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // 键盘移动时滚动到真实选中会话，避免回车打开看不见的任务。
    private func scrollSelection(using proxy: ScrollViewProxy) {
        guard let session = model.selectedSession else {
            return
        }
        proxy.scrollTo(session.id, anchor: .center)
    }

    // 使用整数大字号和更清晰的字重；标题仍限制为约十二个 16pt 中文字宽。
    private func compactFloatingTaskRow(_ session: CodexSession) -> some View {
        let isSelected = model.selectedSession?.id == session.id
        let isRunning = isFloatingTaskRunning(session)
        return Button {
            onSelectSession(session)
        } label: {
            HStack(spacing: 6) {
                taskSourceIcon(session, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.displayTitle)
                        .font(fontSettings.font(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.94))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 192, alignment: .leading)
                    HStack(spacing: 4) {
                        Text(session.sourceLabel)
                            .foregroundStyle(.white.opacity(0.52))
                            .fixedSize()
                        Text(session.cwdHint)
                            .foregroundStyle(directoryColorSettings.color)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(session.cwd)
                        if session.orcaTarget != nil {
                            Text(session.activityText)
                                .foregroundStyle(.white.opacity(0.52))
                                .lineLimit(1)
                        }
                    }
                    .font(fontSettings.font(size: 12, weight: .medium))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // 线程类型紧靠状态左侧，两者靠右排列，不随项目目录长度移动。
                if let threadKind = session.threadKind {
                    SessionThreadKindBadge(kind: threadKind, scale: 1, isCompact: true)
                        .font(fontSettings.font(size: 11, weight: .medium))
                }
                Text(compactFloatingStatusText(session))
                    .font(fontSettings.font(size: 13, weight: .medium))
                    .foregroundStyle(floatingStatusForeground(session))
                    .padding(.horizontal, 6)
                    .frame(height: 24)
                    .background(Capsule().fill(floatingStatusBackground(session)))
                    .fixedSize(horizontal: true, vertical: false)
            }
            // 10pt 用于卡片内部内容，背景和边框按卡片外缘绘制。
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(ZStack {
                isRunning ? floatingTaskStatusBackground(session).opacity(0.45) : Color.white.opacity(isSelected ? 0.04 : 0)
                // 复用完整面板的运行态粒子与效果偏好，动画只绘制在当前行文字下方。
                if isRunning && model.isWindowVisible {
                    RunningTaskParticleBackground(effect: particleEffectSettings.effect)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous)))
            // 沿用主窗口的圆角、颜色和线宽，内描边避免小窗边缘裁掉半条边框。
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(isRunning ? Color(red: 0.941, green: 0.725, blue: 0.325).opacity(0.82) : Color(red: 0.165, green: 0.188, blue: 0.216), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(session.displayTitle))
        .accessibilityValue(Text("\(session.sourceLabel)，\(session.cwdHint)，\(compactFloatingStatusText(session))"))
        .help("\(session.displayTitle)\n\(session.cwd)")
    }

    // 只缩短可信运行和完成文案，未知、等待、失败等状态继续保留原语义。
    private func compactFloatingStatusText(_ session: CodexSession) -> String {
        if completionReadStore.isUnread(session) {
            return "待查看"
        }
        if isFloatingTaskRunning(session) {
            return "运行"
        }
        if session.isListCompleted {
            return "完成"
        }
        return session.statusLabel
    }

    // Dashboard 卡片使用完整黑色圆角外壳，内部直接排列任务行和底部 Token 摘要。
    private var floatingCard: some View {
        VStack(spacing: 10) {
            floatingHeader
                .frame(height: floatingHeaderHitSize)
            floatingTaskList
                .frame(height: floatingTaskListHeight)
            tokenSummaryFooter
                .frame(height: 38)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .frame(width: floatingDashboardSettings.size.width, height: floatingDashboardSettings.size.height)
        // 石墨外壳与任务卡分层，避免半透明青蓝色污染整块面板。
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color(red: 0.055, green: 0.063, blue: 0.071)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color(red: 0.165, green: 0.188, blue: 0.216), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // 标题栏提供真实的常驻、设置和关闭行为，并显示图钉选中态。
    private var floatingHeader: some View {
        HStack(spacing: 9) {
            // 与小窗一致，标识按自然宽度布局，避免固定宽度让图标伸出左侧对齐线。
            floatingAssistantIcon
                .font(fontSettings.font(size: 18, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.20, green: 0.78, blue: 1.0)], startPoint: .top, endPoint: .bottom))
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: 24, alignment: .leading)
            Text("Codex 悬浮助手")
                .font(fontSettings.font(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
            // 跳转失败保留在标题栏提示，避免移除任务分组后丢失反馈。
            if let jumpError = model.jumpError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(fontSettings.font(size: 11, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.58))
                    .help(jumpError)
            }
            Spacer(minLength: 0)
            // 相邻热区独立排列，省去额外空隙以容纳完整面板的五个工具按钮。
            HStack(spacing: 0) {
                // 所有完整面板都提供小窗入口，独立详情由控制器切回原小窗。
                floatingHeaderButton(systemName: "arrow.down.right.and.arrow.up.left", help: "切换到精简小窗", action: onToggleCompactMode)
                // 与右侧工具按钮保持一致，提示清除范围和对应的官方快捷键。
                floatingHeaderButton(systemName: "checkmark.bubble", help: "清除所有聊天未读标记（⇧ Esc）", action: onClearAllUnread)
                    .accessibilityLabel("清除所有聊天未读标记")
                floatingHeaderButton(systemName: model.isPinned ? "pin.fill" : "pin", help: model.isPinned ? "取消常驻" : "常驻面板", isActive: model.isPinned, action: onTogglePin)
                floatingHeaderButton(systemName: "gearshape", help: "打开设置", action: onOpenSettings)
                floatingHeaderButton(systemName: "xmark", help: "关闭面板", action: onClose)
            }
        }
        // 左侧复用任务列表的 6pt 内边距，右侧按钮继续保留原有间距。
        .padding(.leading, 6)
        .padding(.trailing, 4)
    }

    // visionpro 在新系统上更接近参考标识，macOS 13 保留可见的 CPU 回退。
    @ViewBuilder private var floatingAssistantIcon: some View {
        if #available(macOS 14.0, *) {
            Image(systemName: "visionpro")
        } else {
            Image(systemName: "cpu")
        }
    }

    // 两种标题栏保留各自图标尺寸，共用 40pt 热区及悬浮反馈。
    private func floatingHeaderButton(systemName: String, help: String, isActive: Bool = false, size: CGFloat = 26, action: @escaping () -> Void) -> some View {
        // 图钉选中时图标名称会变化，使用稳定标识避免悬浮高亮中断。
        let buttonID = systemName == "pin.fill" ? "pin" : systemName
        let isHovered = hoveredFloatingHeaderButton == buttonID
        return Button(action: action) {
            Image(systemName: systemName)
                .font(fontSettings.font(size: 13 * size / 26, weight: .semibold))
                .foregroundStyle(isActive ? Color(red: 0.44, green: 0.76, blue: 1.0) : .white.opacity(isHovered ? 1 : 0.66))
                .frame(width: size, height: size)
                .background(Circle().fill(isActive ? Color(red: 0.08, green: 0.28, blue: 0.68).opacity(0.70) : Color.clear))
                // 底色和命中范围覆盖同一热区，移入时明确提示可点击范围。
                .frame(width: max(floatingHeaderHitSize, size), height: max(floatingHeaderHitSize, size))
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(isHovered ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            if isHovering {
                hoveredFloatingHeaderButton = buttonID
            } else if hoveredFloatingHeaderButton == buttonID {
                hoveredFloatingHeaderButton = nil
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help(help)
        .accessibilityLabel(help)
    }

    // 主区最多展示 15 条真实主任务，超过可视区域时在卡片内滚动。
    private var floatingTaskList: some View {
        Group {
            if model.visibleSessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(fontSettings.font(size: 22))
                    Text("暂无任务")
                        .font(fontSettings.font(size: 12))
                }
                .foregroundStyle(.white.opacity(0.40))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(model.visibleSessions) { session in
                                floatingTaskRow(session)
                                    .id(session.id)
                            }
                        }
                        // 顶部和两侧留白与任务间距一致，避免首行与边缘描边被裁切。
                        .padding([.top, .horizontal], 6)
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                    .scrollIndicators(.never)
                    .onAppear {
                        scrollSelection(using: proxy)
                    }
                    .onChange(of: model.selectedSessionIndex) { _ in
                        scrollSelection(using: proxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // Token 仅在底部汇总，输入值包含缓存并单独标出其中缓存量。
    private var tokenSummaryFooter: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
            // 分割线下方单独占满余下高度，与任务卡左边缘对齐且上下居中。
            HStack(spacing: 0) {
                Text(tokenSummaryText)
                    .font(fontSettings.font(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 0)
            }
            .padding(.leading, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    // 扣除顶部 14pt、标题栏、底部摘要 38pt 和两段 10pt 间距，剩余高度交给任务区。
    private var floatingTaskListHeight: CGFloat { max(0, floatingDashboardSettings.size.height - (14 + floatingHeaderHitSize + 38 + 2 * 10)) }

    private func floatingTaskRow(_ session: CodexSession) -> some View {
        let isSelected = model.selectedSession?.id == session.id
        let isRunning = isFloatingTaskRunning(session)
        let idleBorder = isSelected ? Color.white.opacity(0.24) : Color(red: 0.165, green: 0.188, blue: 0.216)
        let border = isRunning ? Color(red: 0.941, green: 0.725, blue: 0.325).opacity(0.82) : idleBorder
        return Button {
            onSelectSession(session)
        } label: {
            HStack(spacing: 8) {
                taskSourceIcon(session, size: 30)
                VStack(alignment: .leading, spacing: 4) {
                    // 类型标签独立于状态胶囊，同名任务也能识别主线程和侧边栏。
                    HStack(spacing: 6) {
                        Text(session.displayTitle)
                            .font(fontSettings.font(size: 19.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                        if let threadKind = session.threadKind {
                            SessionThreadKindBadge(kind: threadKind, scale: 1)
                                .font(fontSettings.font(size: 11, weight: .medium))
                        }
                    }
                    HStack(spacing: 0) {
                        Text("\(session.sourceLabel) · ").fixedSize()
                        Text(session.cwdHint).foregroundStyle(directoryColorSettings.color)
                        Text(floatingTaskSubtitleDetails(session))
                    }
                    .font(fontSettings.font(size: 15))
                    .foregroundStyle(.white.opacity(0.54))
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(floatingStatusText(for: session))
                    .font(fontSettings.font(size: 15))
                    .foregroundStyle(floatingStatusForeground(session))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(Capsule().fill(floatingStatusBackground(session)))
            }
            .padding(.horizontal, 10)
            .frame(height: 62)
            .background(ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(red: 0.090, green: 0.102, blue: 0.118))
                // 运行态在内容下方绘制用户选择的粒子效果，保持文字和按钮命中不受影响。
                if isRunning && model.isWindowVisible {
                    RunningTaskParticleBackground(effect: particleEffectSettings.effect)
                }
            }.clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(session.displayTitle))
        .accessibilityValue(Text("\(session.sourceLabel)，\(session.cwdHint)，\(floatingStatusText(for: session))"))
    }

    // 只有当前文案语义为运行中的黄灯任务播放粒子，等待处理和停滞状态保持静止。
    private func isFloatingTaskRunning(_ session: CodexSession) -> Bool {
        session.lifecycle == .running && session.attention == nil
    }

    // 图标按会话来源选择，行的辅助功能说明已经包含来源。
    private func taskSourceIcon(_ session: CodexSession, size: CGFloat) -> some View {
        let isOrca = session.orcaTarget != nil
        let icon = isOrca ? Self.orcaTaskIcon : Self.chatGPTTaskIcon
        return Group {
            if let icon {
                Image(nsImage: icon)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: isOrca ? "water.waves" : "bubble.left.fill")
                    .font(.system(size: size * 0.6, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.76))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private static func taskApplicationIcon(preferredURL: URL, bundleIdentifiers: [String]) -> NSImage? {
        let workspace = NSWorkspace.shared
        if FileManager.default.fileExists(atPath: preferredURL.path) {
            return workspace.icon(forFile: preferredURL.path)
        }
        let applicationURL = bundleIdentifiers.lazy.compactMap { workspace.urlForApplication(withBundleIdentifier: $0) }.first
        return applicationURL.map { workspace.icon(forFile: $0.path) }
    }

    private func floatingTaskColor(_ session: CodexSession) -> Color {
        switch session.status {
        case .red:
            return Color(red: 0.878, green: 0.478, blue: 0.463)
        case .yellow:
            return Color(red: 0.851, green: 0.604, blue: 0.212)
        case .green:
            return Color(red: 0.204, green: 0.827, blue: 0.600)
        }
    }

    // 深色状态底保留可读性，并让翡翠色只落在完成态，琥珀色只用于需关注任务。
    private func floatingTaskStatusBackground(_ session: CodexSession) -> Color {
        switch session.status {
        case .red:
            return Color(red: 0.282, green: 0.149, blue: 0.165)
        case .yellow:
            return Color(red: 0.231, green: 0.176, blue: 0.106)
        case .green:
            return Color(red: 0.071, green: 0.247, blue: 0.220)
        }
    }

    // 待查看使用设计稿中的蓝底白字，其余状态继续沿用现有红黄绿配色。
    private func floatingStatusForeground(_ session: CodexSession) -> Color {
        completionReadStore.isUnread(session) ? .white.opacity(0.96) : floatingTaskColor(session)
    }

    private func floatingStatusBackground(_ session: CodexSession) -> Color {
        completionReadStore.isUnread(session) ? Color(red: 0.035, green: 0.424, blue: 0.839) : floatingTaskStatusBackground(session)
    }

    // 副标题组合工作目录和原始 title，目录本身由独立 Text 使用用户选择的颜色。
    private func floatingTaskSubtitleDetails(_ session: CodexSession) -> String {
        if session.orcaTarget != nil {
            return " · \(session.activityText)"
        }
        guard let sourceTitle = session.displaySourceTitle else { return "" }
        return " · \(sourceTitle)"
    }

    private func floatingStatusText(for session: CodexSession) -> String {
        if completionReadStore.isUnread(session) { return "待查看" }
        return session.statusLabel
    }

    private var tokenSummaryText: String {
        let usage = model.state.todayTokenUsage
        let warning = usage.errorMessage == nil ? "" : " · 统计不完整"
        return "输入 \(compactTokenCount(usage.inputTokens))，其中缓存 \(compactTokenCount(usage.cachedInputTokens))；输出 \(compactTokenCount(usage.outputTokens))；总 \(compactTokenCount(usage.totalTokens))\(warning)"
    }

    private func compactTokenCount(_ value: Int64) -> String {
        if value >= 1_000_000 {
            return "\((Double(value) / 1_000_000).formatted(.number.precision(.fractionLength(0...2))))M"
        }
        if value >= 1_000 {
            return "\((Double(value) / 1_000).formatted(.number.precision(.fractionLength(0...2))))K"
        }
        return value.formatted(.number.grouping(.automatic))
    }

    // 顶部区域在收起和展开时都显示当前 thread 摘要。
    private var notchHeader: some View {
        Group {
            if model.isExpanded {
                expandedHeader
            } else {
                collapsedHeader
            }
        }
        .frame(height: notchHeaderHeight)
    }

    // 收起态沿用状态栏高度，展开态首行包含下方留白以匹配分割线前的真实行高。
    private var notchHeaderHeight: CGFloat {
        model.isExpanded ? NotchWindowMetrics.expandedHeaderHeight(collapsedHeight: model.collapsedHeight, scale: expandedContentScale) : model.collapsedHeight
    }

    // 列表高度由窗口总高反推，内容不足时跟随收缩，内容过多时在内部滚动。
    private var expandedListHeight: CGFloat {
        NotchWindowMetrics.expandedScrollHeight(for: model.state, collapsedHeight: model.collapsedHeight, hasJumpError: model.jumpError != nil, scale: model.expandedScale)
    }

    // 收起态显示状态点、最新对话短句和完成进度，保持在状态栏高度内。
    private var collapsedHeader: some View {
        HStack(alignment: .center, spacing: 7) {
            let currentSession = collapsedDisplaySession
            StatusDot(status: currentSession?.status ?? model.state.aggregateStatus, size: 14)
            Text(collapsedTitle(for: currentSession))
                .font(fontSettings.font(size: 13))
                .foregroundStyle(.white.opacity(0.90))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 16, alignment: .center)
                .id(currentSession?.id ?? "empty")
            Text(collapsedProgressText)
                .font(fontSettings.font(size: 11))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .monospacedDigit()
                .frame(height: 14, alignment: .center)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .contentShape(Rectangle())
    }

    // 收起态只轮播运行、等待或失败任务，未知和已停止任务不再持续冒充运行。
    private var collapsedCarouselSessions: [CodexSession] {
        let activeSessions = model.state.sessions.filter { $0.lifecycle == .running || $0.lifecycle == .waitingInput || $0.lifecycle == .failed }
        return activeSessions.isEmpty ? Array(model.state.sessions.prefix(1)) : activeSessions
    }

    private var collapsedDisplaySession: CodexSession? {
        guard !collapsedCarouselSessions.isEmpty else { return nil }
        return collapsedCarouselSessions[collapsedCarouselPosition]
    }

    private var collapsedCarouselPosition: Int {
        guard !collapsedCarouselSessions.isEmpty else { return 0 }
        return collapsedCarouselIndex % collapsedCarouselSessions.count
    }

    private var collapsedProgressText: String {
        let total = model.state.sessions.count
        guard total > 0 else { return "0/0" }
        let completed = model.state.sessions.filter(\.isCompleted).count
        return "\(completed)/\(total)"
    }

    private func advanceCollapsedCarousel() {
        let total = collapsedCarouselSessions.count
        guard !model.isExpanded, total > 1 else { return }
        // 轮播切换只影响收起态文字，不触发展开面板布局变化。
        collapsedCarouselIndex = (collapsedCarouselIndex + 1) % total
    }

    private func normalizeCollapsedCarouselIndex() {
        let total = collapsedCarouselSessions.count
        guard total > 0 else {
            collapsedCarouselIndex = 0
            return
        }
        collapsedCarouselIndex = collapsedCarouselIndex % total
    }

    // 展开态优先展示最新 thread 和它的当前状态。
    private var expandedHeader: some View {
        HStack(alignment: .center, spacing: 8 * expandedContentScale) {
            let currentSession = model.state.sessions.first
            StatusDot(status: currentSession?.status ?? model.state.aggregateStatus, size: 14 * expandedContentScale)
            Text(collapsedTitle(for: currentSession))
                .font(fontSettings.font(size: 14 * expandedContentScale))
                .foregroundStyle(.white.opacity(0.90))
                .lineLimit(1)
                .frame(height: model.collapsedHeight * expandedContentScale, alignment: .center)
            Text(collapsedStatusText(for: currentSession))
                .font(fontSettings.font(size: 12 * expandedContentScale))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .frame(height: model.collapsedHeight * expandedContentScale, alignment: .center)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, NotchWindowMetrics.expandedRowInnerInset * expandedContentScale)
        .contentShape(Rectangle())
    }

    // 展开态展示最近会话列表，点击行只抛出回调给后续路由任务。
    private var expandedList: some View {
        VStack(spacing: NotchWindowMetrics.expandedListSpacing * expandedContentScale) {
            Divider()
                .frame(height: NotchWindowMetrics.expandedDividerHeight)
                .overlay(Color.white.opacity(0.12))
            if let jumpError = model.jumpError {
                Text(jumpError)
                    .font(fontSettings.font(size: 11 * expandedContentScale))
                    .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.58))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // 展开态展示 reader 的短错误，避免首次失败被误判为健康。
            if let readerError = model.state.errorMessage {
                Text(shortError(readerError))
                    .font(fontSettings.font(size: 11 * expandedContentScale))
                    .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.58))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // 列表区域随内容收缩，超过最大窗口高度时在内部滚动而不是撑破窗口。
            ScrollViewReader { proxy in
                ScrollView {
                    if model.visibleSessions.isEmpty {
                        Text("暂无活跃会话")
                            .font(fontSettings.font(size: 13 * expandedContentScale))
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(maxWidth: .infinity, minHeight: 46 * expandedContentScale)
                    } else {
                        VStack(spacing: NotchWindowMetrics.expandedListSpacing * expandedContentScale) {
                            ForEach(Array(model.visibleSessions.enumerated()), id: \.element.id) { index, session in
                                SessionRow(session: session, isSelected: index == model.selectedSessionIndex, scale: expandedContentScale, onOpen: {
                                    onSelectSession(session)
                                })
                                .id(session.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
                .scrollIndicators(.never)
                .onChange(of: model.selectedSessionIndex) { _ in
                    scrollSelection(using: proxy)
                }
                .onChange(of: model.isExpanded) { isExpanded in
                    if isExpanded {
                        scrollSelection(using: proxy)
                    }
                }
            }
            .frame(height: expandedListHeight)
            .frame(maxWidth: .infinity)
        }
    }

    private func relativeText(for date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "刚刚" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        return "\(hours) 小时前"
    }

    private func collapsedTitle(for session: CodexSession?) -> String {
        guard let session else { return model.state.errorMessage == nil ? "暂无会话" : "读取错误" }
        if let latestMessage = session.latestMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !latestMessage.isEmpty {
            return latestMessage
        }
        let title = session.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? session.id : title
    }

    // 收起态与列表使用同一生命周期文案，不再根据颜色或关键词猜测任务状态。
    private func collapsedStatusText(for session: CodexSession?) -> String { session?.statusLabel ?? (model.state.errorMessage == nil ? "空闲" : "失败") }

    // 展开态只展示短错误，避免系统错误占满刘海空间。
    private func shortError(_ message: String) -> String {
        String(message.prefix(96))
    }
}

// 两处任务列表共用香槟金/雾蓝类型标签，固定文字宽度以免被长标题挤掉。
private struct SessionThreadKindBadge: View {
    let kind: SessionThreadKind
    let scale: CGFloat
    // 小窗使用确认图中的“侧边聊天”，其他列表保持现有“侧边栏”文案。
    var isCompact: Bool = false

    // 对齐用户选中的第二版配色，文字、底色和描边按类型成组使用。
    private var palette: (text: Color, fill: Color, border: Color) {
        switch kind {
        case .main:
            return (
                Color(red: 233 / 255, green: 213 / 255, blue: 163 / 255),
                Color(red: 51 / 255, green: 44 / 255, blue: 31 / 255),
                Color(red: 109 / 255, green: 92 / 255, blue: 54 / 255)
            )
        case .sidebar:
            return (
                Color(red: 171 / 255, green: 203 / 255, blue: 213 / 255),
                Color(red: 32 / 255, green: 48 / 255, blue: 57 / 255),
                Color(red: 65 / 255, green: 97 / 255, blue: 110 / 255)
            )
        }
    }

    var body: some View {
        Text(kind == .sidebar && isCompact ? "侧边聊天" : kind.rawValue)
            .foregroundStyle(palette.text)
            .padding(.horizontal, 5 * scale)
            .padding(.vertical, 2 * scale)
            .background(RoundedRectangle(cornerRadius: 4 * scale, style: .continuous).fill(palette.fill))
            .overlay(RoundedRectangle(cornerRadius: 4 * scale, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
            .fixedSize()
    }
}

// 单行会话信息，保持紧凑的桌面工具风格。
private struct SessionRow: View {
    let session: CodexSession
    let isSelected: Bool
    let scale: CGFloat
    let onOpen: () -> Void
    // 列表行单独观察字体设置，避免 SwiftUI 复用行时保留旧字体。
    @ObservedObject private var fontSettings = FontSettings.shared

    var body: some View {
        HStack(spacing: 8 * scale) {
            StatusDot(status: session.status, size: 12 * scale)
                .frame(width: 14 * scale, alignment: .center)
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2 * scale) {
                    // 刘海展开列表沿用相同分类，避免切换入口后丢失任务来源提示。
                    HStack(spacing: 6 * scale) {
                        Text(session.displayTitle)
                            .font(fontSettings.font(size: 14 * scale))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                        if let threadKind = session.threadKind {
                            SessionThreadKindBadge(kind: threadKind, scale: scale)
                                .font(fontSettings.font(size: 9 * scale, weight: .medium))
                        }
                    }
                    if let latestMessage = session.latestMessage {
                        Text(latestMessage)
                            .font(fontSettings.font(size: 11 * scale))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                    HStack(spacing: 6 * scale) {
                        Text(session.sourceLabel)
                            .fixedSize()
                        Text(session.cwdHint)
                            .lineLimit(1)
                        Text(session.activityText)
                            .lineLimit(1)
                        if session.orcaTarget != nil {
                            Text(session.statusLabel)
                                .lineLimit(1)
                        } else if let attention = session.attention {
                            Text(attention.shortLabel)
                                .foregroundStyle(Color(red: 1.0, green: 0.76, blue: 0.34))
                                .lineLimit(1)
                        }
                    }
                    .font(fontSettings.font(size: 11 * scale))
                    .foregroundStyle(.white.opacity(0.50))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(session.displayTitle))
            .accessibilityValue(Text("\(session.sourceLabel)，\(session.cwdHint)，\(session.statusLabel)"))
        }
        .padding(.horizontal, 8 * scale)
        .padding(.vertical, 6 * scale)
        .frame(height: (session.latestMessage == nil ? 46 : 58) * scale)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7 * scale, style: .continuous).fill(isSelected ? Color.white.opacity(0.14) : Color.white.opacity(0.055)))
        .overlay(RoundedRectangle(cornerRadius: 7 * scale, style: .continuous).stroke(isSelected ? Color.white.opacity(0.16) : Color.clear, lineWidth: 1))
    }
}

// 自定义刘海背景支持方形顶部和圆角底部，避免收起态从状态栏里露出完整胶囊边。
private struct NotchBackgroundShape: Shape {
    let topRadius: CGFloat
    let bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = min(max(0, topRadius), rect.width / 2, rect.height / 2)
        let bottom = min(max(0, bottomRadius), rect.width / 2, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + top, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY))
        if top > 0 {
            path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + top), control: CGPoint(x: rect.maxX, y: rect.minY))
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
        if bottom > 0 {
            path.addQuadCurve(to: CGPoint(x: rect.maxX - bottom, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        path.addLine(to: CGPoint(x: rect.minX + bottom, y: rect.maxY))
        if bottom > 0 {
            path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - bottom), control: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + top))
        if top > 0 {
            path.addQuadCurve(to: CGPoint(x: rect.minX + top, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        }
        path.closeSubpath()
        return path
    }
}

// 状态灯使用插画化深蓝外壳、白色描边和大比例发光灯面，贴近智能交通插画风格。
private struct StatusDot: View {
    let status: SessionStatus
    let size: CGFloat
    @State private var isBlinking = true

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color(red: 0.10, green: 0.18, blue: 0.27), Color(red: 0.02, green: 0.06, blue: 0.11)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle()
                .stroke(Color.white.opacity(0.78), lineWidth: max(0.7, size * 0.075))
                .padding(size * 0.05)
            Circle()
                .stroke(Color(red: 0.01, green: 0.03, blue: 0.06).opacity(0.95), lineWidth: max(1.2, size * 0.16))
                .padding(size * 0.10)
            Circle()
                .fill(RadialGradient(colors: [highlightColor.opacity(0.95 * dotOpacity), color.opacity(dotOpacity), deepColor.opacity(dotOpacity)], center: UnitPoint(x: 0.40, y: 0.34), startRadius: 0, endRadius: size * 0.46))
                .padding(size * 0.16)
            Circle()
                .stroke(Color.white.opacity(0.22), lineWidth: max(0.5, size * 0.035))
                .padding(size * 0.16)
            if status == .green {
                Circle()
                    .fill(Color(red: 0.58, green: 1.0, blue: 0.78).opacity(0.26))
                    .frame(width: max(2, size * 0.18), height: max(2, size * 0.18))
                    .offset(x: -size * 0.10, y: -size * 0.12)
            } else {
                // 红黄灯保留点阵和弧光，绿灯不画这些高亮，避免小尺寸下看成黄绿叠加。
                ForEach(Self.textureOffsets.indices, id: \.self) { index in
                    let offset = Self.textureOffsets[index]
                    Circle()
                        .fill(Color.white.opacity(0.18 * dotOpacity))
                        .frame(width: max(1, size * 0.055), height: max(1, size * 0.055))
                        .offset(x: offset.x * size, y: offset.y * size)
                }
                Circle()
                    .trim(from: 0.58, to: 0.78)
                    .stroke(Color.white.opacity(0.76 * dotOpacity), style: StrokeStyle(lineWidth: max(1, size * 0.09), lineCap: .round))
                    .padding(size * 0.22)
                    .rotationEffect(.degrees(-18))
            }
        }
        .frame(width: size, height: size)
        .shadow(color: color.opacity(0.40 * dotOpacity), radius: max(1.2, size * 0.16), x: 0, y: 0)
        .task(id: status) {
            isBlinking = true
            guard status != .green else { return }
            withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                isBlinking = false
            }
        }
    }

    private var color: Color {
        switch status {
        case .red:
            return Color(red: 1.0, green: 0.25, blue: 0.22)
        case .yellow:
            return Color(red: 1.0, green: 0.92, blue: 0.10)
        case .green:
            return Color(red: 0.08, green: 0.82, blue: 0.42)
        }
    }

    private var highlightColor: Color {
        switch status {
        case .red:
            return Color(red: 1.0, green: 0.45, blue: 0.42)
        case .yellow:
            return Color(red: 1.0, green: 0.83, blue: 0.25)
        case .green:
            return Color(red: 0.18, green: 0.98, blue: 0.58)
        }
    }

    private var deepColor: Color {
        switch status {
        case .red:
            return Color(red: 0.42, green: 0.01, blue: 0.0)
        case .yellow:
            return Color(red: 0.64, green: 0.32, blue: 0.0)
        case .green:
            return Color(red: 0.0, green: 0.30, blue: 0.18)
        }
    }

    private var dotOpacity: Double {
        guard status != .green else { return 1.0 }
        return isBlinking ? 1.0 : 0.45
    }

    private static let textureOffsets: [CGPoint] = [
        CGPoint(x: -0.18, y: -0.20),
        CGPoint(x: 0.0, y: -0.22),
        CGPoint(x: 0.18, y: -0.20),
        CGPoint(x: -0.28, y: -0.04),
        CGPoint(x: -0.10, y: -0.04),
        CGPoint(x: 0.10, y: -0.04),
        CGPoint(x: 0.28, y: -0.04),
        CGPoint(x: -0.18, y: 0.12),
        CGPoint(x: 0.0, y: 0.12),
        CGPoint(x: 0.18, y: 0.12),
        CGPoint(x: -0.08, y: 0.28),
        CGPoint(x: 0.10, y: 0.28)
    ]
}
