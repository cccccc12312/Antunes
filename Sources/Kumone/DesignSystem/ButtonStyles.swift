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
/// ProMotion 设备前台强制 120Hz 刷新控制器；仅在支持 >60Hz 的屏幕且应用处于前台激活态时运行，
/// 退后台或锁屏时自动暂停，避免额外功耗。
@MainActor
final class HighRefreshRateController: NSObject {
    static let shared = HighRefreshRateController()

    private var displayLink: CADisplayLink?
    private var enabled = false
    private var observersInstalled = false

    private override init() {
        super.init()
    }

    func apply(enabled: Bool) {
        self.enabled = enabled
        installObserversIfNeeded()
        updateDisplayLink()
    }

    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateDisplayLink() }
        }
        center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pauseDisplayLink() }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pauseDisplayLink() }
        }
    }

    private func updateDisplayLink() {
        guard enabled,
              UIApplication.shared.applicationState != .background,
              UIScreen.main.maximumFramesPerSecond > 60 else {
            invalidateDisplayLink()
            return
        }
        if let link = displayLink {
            link.isPaused = false
            return
        }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        let maxFPS = Float(min(120, UIScreen.main.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, maxFPS), maximum: maxFPS, preferred: maxFPS)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func pauseDisplayLink() {
        displayLink?.isPaused = true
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

    @ViewBuilder
    func body(content: Content) -> some View {
        if platformColors {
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
