import SwiftUI
#if os(iOS)
import UIKit
#endif

/// One feedback source for SwiftUI actions, native controls and custom gestures.
@MainActor
enum AppTouchFeedback {
    #if os(iOS)
    private static let generator = UISelectionFeedbackGenerator()
    private static var lastFeedback = -Double.infinity
    private static var lastPress = -Double.infinity

    static var enabled: Bool { UserDefaults.standard.bool(forKey: "touchFeedback") }

    static func prepare() {
        if enabled { generator.prepare() }
    }

    static func markButtonPress() {
        lastPress = ProcessInfo.processInfo.systemUptime
    }

    static func completedTap(startedAt: TimeInterval, interactive: Bool) {
        // A press alone may turn into a scroll. Only a completed tap consumes it.
        if interactive || lastPress >= startedAt { perform() }
    }
    #endif

    static func perform() {
        #if os(iOS)
        guard enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // A single action can arrive from both the window and a control.
        guard now - lastFeedback >= 0.065 else { return }
        lastFeedback = now
        generator.selectionChanged()
        #endif
    }
}

extension View {
    @ViewBuilder func trackFeedbackPress(_ pressed: Bool) -> some View {
        #if os(iOS)
        onChange(of: pressed) { down in
            if down { AppTouchFeedback.markButtonPress() }
        }
        #else
        self
        #endif
    }
}

/// Cards that scale up on hover, scale down on press, with a soft shadow.
struct InteractiveCardStyle: ButtonStyle {
    var showShadow = true
    var hoverScale: CGFloat = 1.02
    var pressScale: CGFloat = 0.98

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .scaleEffect(configuration.isPressed ? pressScale : (isHovering ? hoverScale : 1.0))
            .shadow(
                color: showShadow && isHovering ? .black.opacity(0.15) : .clear,
                radius: isHovering ? 12 : 0,
                x: 0,
                y: isHovering ? 4 : 0
            )
            .animation(AppAnimation.spring, value: configuration.isPressed)
            .animation(AppAnimation.spring, value: isHovering)
            .onHover { isHovering = $0 }
        #else
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .opacity(configuration.isPressed ? 0.8 : 1.0)
        #endif
    }
}

/// List rows with a hover background highlight.
struct InteractiveRowStyle: ButtonStyle {
    var cornerRadius: CGFloat = Theme.Radius.standard
    var hoverColor: Color = .primary.opacity(0.06)

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovering || configuration.isPressed ? hoverColor : .clear)
            )
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(AppAnimation.quick, value: configuration.isPressed)
            .animation(AppAnimation.quick, value: isHovering)
            .onHover { isHovering = $0 }
        #else
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? hoverColor : .clear)
            )
            .opacity(configuration.isPressed ? 0.8 : 1.0)
            .animation(AppAnimation.quick, value: configuration.isPressed)
        #endif
    }
}

/// Subtle press feedback for icon buttons.
struct PressableButtonStyle: ButtonStyle {
    var pressScale: CGFloat = 0.9

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .scaleEffect(configuration.isPressed ? pressScale : 1.0)
            .opacity(configuration.isPressed ? 0.7 : 1.0)
            .animation(AppAnimation.quick, value: configuration.isPressed)
    }
}

/// Filter chips (category pickers).
struct ChipButtonStyle: ButtonStyle {
    var isSelected: Bool

    #if os(macOS)
    @State private var isHovering = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        #if os(macOS)
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(
                    isSelected
                        ? AnyShapeStyle(Theme.accent)
                        : AnyShapeStyle(.primary.opacity(isHovering ? 0.1 : 0.06))
                )
            )
            .foregroundStyle(isSelected ? Theme.onAccent : .primary)
            .scaleEffect(configuration.isPressed ? 0.95 : (isHovering ? 1.03 : 1.0))
            .animation(AppAnimation.spring, value: configuration.isPressed)
            .animation(AppAnimation.spring, value: isHovering)
            .onHover { isHovering = $0 }
        #else
        configuration.label
            .trackFeedbackPress(configuration.isPressed)
            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(
                    isSelected
                        ? AnyShapeStyle(Theme.accent)
                        : AnyShapeStyle(.primary.opacity(0.06))
                )
            )
            .foregroundStyle(isSelected ? Theme.onAccent : .primary)
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(AppAnimation.spring, value: configuration.isPressed)
        #endif
    }
}

extension ButtonStyle where Self == InteractiveCardStyle {
    static var interactiveCard: InteractiveCardStyle { InteractiveCardStyle() }
}

extension ButtonStyle where Self == InteractiveRowStyle {
    static var interactiveRow: InteractiveRowStyle { InteractiveRowStyle() }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}

#if os(iOS)
/// ProMotion 设备前台强制 120Hz 刷新控制器（适配 iPhone 17 / iOS 18+ `UIUpdateLink` 与旧版 `CADisplayLink`）。
/// 仅在用户开启「强制 120 帧」、屏幕支持 >60Hz、应用处于前台激活态、且未开启低电量模式/严重过热时启用；
/// 退后台或锁屏立即停用，回前台重新绑定活跃 `UIWindowScene`，避免刷新率回落。
@MainActor
final class HighRefreshRateController: NSObject {
    static let shared = HighRefreshRateController()

    /// iOS 18+ 按 `UIWindowScene` 绑定的 `UIUpdateLink`（为兼容 iOS 16 部署目标以 `AnyObject` 持有）。
    private var updateLinks: [ObjectIdentifier: AnyObject] = [:]
    /// iOS 16–17 回退使用的 `CADisplayLink`。
    private var displayLink: CADisplayLink?
    private var enabled = false
    private var observersInstalled = false

    private override init() {
        super.init()
    }

    func apply(enabled: Bool) {
        self.enabled = enabled
        installObserversIfNeeded()
        refresh()
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        let refreshNotifications: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.willEnterForegroundNotification,
            UIScene.didActivateNotification,
            Notification.Name.NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ]
        for name in refreshNotifications {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        }
        let suspendNotifications: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification,
            UIScene.didEnterBackgroundNotification,
        ]
        for name in suspendNotifications {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.teardownLinks() }
            }
        }
    }

    private var activeWindowScenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
    }

    private var canUseHighRefreshRate: Bool {
        guard enabled,
              UIApplication.shared.applicationState != .background,
              !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState != .critical else {
            return false
        }
        return true
    }

    private func refresh() {
        guard canUseHighRefreshRate else {
            teardownLinks()
            return
        }
        if #available(iOS 18.0, *) {
            invalidateDisplayLink()
            syncUpdateLinks()
        } else {
            syncLegacyDisplayLink()
        }
    }

    @available(iOS 18.0, *)
    private func syncUpdateLinks() {
        let scenes = activeWindowScenes.filter { $0.screen.maximumFramesPerSecond > 60 }
        let validIDs = Set(scenes.map { ObjectIdentifier($0) })
        for (id, raw) in updateLinks where !validIDs.contains(id) {
            (raw as? UIUpdateLink)?.isEnabled = false
            updateLinks.removeValue(forKey: id)
        }
        for scene in scenes {
            let id = ObjectIdentifier(scene)
            let maxFPS = Float(min(120, scene.screen.maximumFramesPerSecond))
            let range = CAFrameRateRange(minimum: min(80, maxFPS), maximum: maxFPS, preferred: maxFPS)
            let link: UIUpdateLink
            if let existing = updateLinks[id] as? UIUpdateLink {
                link = existing
            } else {
                link = UIUpdateLink(windowScene: scene) { _, _ in }
                updateLinks[id] = link
            }
            link.requiresContinuousUpdates = true
            link.preferredFrameRateRange = range
            link.isEnabled = true
        }
    }

    private func syncLegacyDisplayLink() {
        let screenMaxFPS = activeWindowScenes.map { $0.screen.maximumFramesPerSecond }.max()
            ?? UIScreen.main.maximumFramesPerSecond
        guard screenMaxFPS > 60 else {
            invalidateDisplayLink()
            return
        }
        invalidateDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        let maxFPS = Float(min(120, screenMaxFPS))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, maxFPS), maximum: maxFPS, preferred: maxFPS)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func teardownLinks() {
        if #available(iOS 18.0, *) {
            for raw in updateLinks.values {
                (raw as? UIUpdateLink)?.isEnabled = false
            }
            updateLinks.removeAll()
        }
        invalidateDisplayLink()
    }

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick() {}
}

/// 关闭「平台主题色」后保留系统原生开关（不改动尺寸与交互），仅修正开启态轨道 tint 颜色，
/// 避免暗色模式下纯白轨道与原生白色拨片融为一体。
struct MonochromeSwitchTintToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Theme.monochromeSwitchTint)
    }
}

struct AppToggleStyleModifier: ViewModifier {
    @AppStorage("settings.platformColors") private var platformColors = true
    // 自定义主题色覆盖黑白单色（见 Theme）：启用时开关轨道走根视图的
    // Theme.accent tint，不再用黑白修正色。
    @AppStorage(Theme.customAccentStorageKey) private var customThemeColorHex = ""
    // 默认 true 兼容旧存档（选过颜色即启用）；没选颜色时 hex 为空不影响判断。
    // 默认值与 Theme.customAccentEnabled 一致：旧存档选过颜色才默认开，
    // 避免首帧开关轨道样式与实际主题色短暂不一致。
    @AppStorage(Theme.customAccentEnabledStorageKey) private var customThemeColorEnabled = Theme.customAccentEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if platformColors || (customThemeColorEnabled && !customThemeColorHex.isEmpty) {
            content.toggleStyle(.automatic)
        } else {
            content.toggleStyle(MonochromeSwitchTintToggleStyle())
        }
    }
}
#endif

extension ButtonStyle where Self == ChipButtonStyle {
    static func chip(isSelected: Bool) -> ChipButtonStyle { ChipButtonStyle(isSelected: isSelected) }
}
