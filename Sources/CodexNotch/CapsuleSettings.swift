import Combine
import CoreGraphics
import Foundation

// 悬浮球入口尺寸使用固定档位，避免自由输入导致图标和光环溢出。
enum CapsuleSize: String, CaseIterable, Identifiable {
    case compact
    case regular
    case large

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .compact:
            return "小"
        case .regular:
            return "默认"
        case .large:
            return "大"
        }
    }

    var dimensions: CGSize {
        switch self {
        case .compact:
            return CGSize(width: 80, height: 80)
        case .regular:
            return CGSize(width: 96, height: 96)
        case .large:
            return CGSize(width: 192, height: 192)
        }
    }
}

// 持久化悬浮入口的尺寸和宠物显示设置。
final class CapsuleSettings: ObservableObject {
    static let shared = CapsuleSettings()
    static let changedNotification = Notification.Name("CodexNotchCapsuleSettingsChanged")
    private static let sizeDefaultsKey = "CodexNotch.capsule.size"
    private static let petVisibilityDefaultsKey = "CodexNotch.capsule.petVisible"

    @Published private(set) var size: CapsuleSize
    @Published private(set) var isPetVisible: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.size = Self.loadSize(from: defaults)
        self.isPetVisible = defaults.object(forKey: Self.petVisibilityDefaultsKey) as? Bool ?? true
    }

    private let defaults: UserDefaults

    // 设置页切换档位后立即保存，并让当前悬浮球窗口同步变更。
    func select(size updatedSize: CapsuleSize) {
        guard size != updatedSize else { return }
        size = updatedSize
        defaults.set(updatedSize.rawValue, forKey: Self.sizeDefaultsKey)
        NotificationCenter.default.post(name: Self.changedNotification, object: self)
    }

    // 与尺寸设置一样，切换时立即保存并发布变化。
    func setPetVisible(_ isVisible: Bool) {
        guard isPetVisible != isVisible else {
            return
        }
        isPetVisible = isVisible
        defaults.set(isVisible, forKey: Self.petVisibilityDefaultsKey)
    }

    private static func loadSize(from defaults: UserDefaults) -> CapsuleSize {
        guard let rawValue = defaults.string(forKey: sizeDefaultsKey), let size = CapsuleSize(rawValue: rawValue) else { return .regular }
        return size
    }
}
