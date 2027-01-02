import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Design tokens: color, radius, spacing, layout metrics.
enum Theme {
    /// Active signed-in music platform across all five supported services.
    nonisolated(unsafe) static var activePlatform: MusicPlatform = .netease

    /// Compatibility accessor for existing QQ Music checks.
    static var isQQActive: Bool {
        get { activePlatform == .qq }
        set {
            if newValue {
                activePlatform = .qq
            } else if activePlatform == .qq {
                activePlatform = .netease
            }
        }
    }

    /// Heart / favorite color: pink-red (#FF4D6D) in non-NetEase modes, Theme.accent in NetEase mode.
    /// 自定义主题色启用时跟随自定义色，保持全应用一个主题色。
    static var heartColor: Color {
        if customAccentComponents != nil { return accent }
        return monochrome ? .primary : activePlatform == .netease ? accent : Color(red: 1.0, green: 77 / 255, blue: 109 / 255)
    }

    private static let neteaseAccent = Color(red: 0.925, green: 0.286, blue: 0.286) // #EC4949
    private static let neteaseAccentDeep = Color(red: 0.788, green: 0.161, blue: 0.161) // #C92929

    private static let kugouAccent: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 26 / 255, green: 163 / 255, blue: 255 / 255, alpha: 1) // #1AA3FF
                : UIColor(red: 0 / 255, green: 153 / 255, blue: 255 / 255, alpha: 1) // #0099FF
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 26 / 255, green: 163 / 255, blue: 255 / 255, alpha: 1) // #1AA3FF
                : NSColor(srgbRed: 0 / 255, green: 153 / 255, blue: 255 / 255, alpha: 1) // #0099FF
        })
        #else
        Color(red: 0.0, green: 0.60, blue: 1.0) // #0099FF
        #endif
    }()
    private static let kugouAccentDeep = Color(red: 0.0, green: 0.44, blue: 0.85) // #0070D9
    private static let kugouAccentLight = Color(red: 0.20, green: 0.71, blue: 1.0) // #33B5FF

    /// 汽水音乐：在 QQ 音乐绿（#27C072 / #1FA862）的基础上加深一档。
    private static let qishuiAccent: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 19 / 255, green: 133 / 255, blue: 72 / 255, alpha: 1) // #138548
                : UIColor(red: 22 / 255, green: 146 / 255, blue: 80 / 255, alpha: 1) // #169250
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 19 / 255, green: 133 / 255, blue: 72 / 255, alpha: 1) // #138548
                : NSColor(srgbRed: 22 / 255, green: 146 / 255, blue: 80 / 255, alpha: 1) // #169250
        })
        #else
        Color(red: 22 / 255, green: 146 / 255, blue: 80 / 255) // #169250
        #endif
    }()
    private static let qishuiAccentDeep = Color(red: 16 / 255, green: 112 / 255, blue: 60 / 255) // #10703C
    private static let qishuiAccentLight = Color(red: 31 / 255, green: 168 / 255, blue: 98 / 255) // #1FA862

    /// 波点音乐：黄色主题。
    private static let bodianAccent: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 242 / 255, green: 183 / 255, blue: 5 / 255, alpha: 1) // #F2B705
                : UIColor(red: 229 / 255, green: 160 / 255, blue: 0 / 255, alpha: 1) // #E5A000
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 242 / 255, green: 183 / 255, blue: 5 / 255, alpha: 1) // #F2B705
                : NSColor(srgbRed: 229 / 255, green: 160 / 255, blue: 0 / 255, alpha: 1) // #E5A000
        })
        #else
        Color(red: 229 / 255, green: 160 / 255, blue: 0 / 255) // #E5A000
        #endif
    }()
    private static let bodianAccentDeep = Color(red: 199 / 255, green: 136 / 255, blue: 0 / 255) // #C78800
    private static let bodianAccentLight = Color(red: 245 / 255, green: 184 / 255, blue: 29 / 255) // #F5B81D

    private static let qqAccent: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 31 / 255, green: 168 / 255, blue: 98 / 255, alpha: 1) // #1FA862
                : UIColor(red: 39 / 255, green: 192 / 255, blue: 114 / 255, alpha: 1) // #27C072
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 31 / 255, green: 168 / 255, blue: 98 / 255, alpha: 1) // #1FA862
                : NSColor(srgbRed: 39 / 255, green: 192 / 255, blue: 114 / 255, alpha: 1) // #27C072
        })
        #else
        Color(red: 39 / 255, green: 192 / 255, blue: 114 / 255) // #27C072
        #endif
    }()

    private static let qqAccentDeep: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 23 / 255, green: 136 / 255, blue: 78 / 255, alpha: 1) // #17884E
                : UIColor(red: 31 / 255, green: 168 / 255, blue: 98 / 255, alpha: 1) // #1FA862
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 23 / 255, green: 136 / 255, blue: 78 / 255, alpha: 1) // #17884E
                : NSColor(srgbRed: 31 / 255, green: 168 / 255, blue: 98 / 255, alpha: 1) // #1FA862
        })
        #else
        Color(red: 31 / 255, green: 168 / 255, blue: 98 / 255) // #1FA862
        #endif
    }()

    private static let qqAccentLight = Color(red: 52 / 255, green: 211 / 255, blue: 130 / 255) // #34D382
    private static let spotifyAccent = Color(red: 29 / 255, green: 185 / 255, blue: 84 / 255) // #1DB954
    private static let spotifyAccentLight = Color(red: 74 / 255, green: 203 / 255, blue: 118 / 255) // #4ACB76
    private static let spotifyAccentDeep = Color(red: 18 / 255, green: 128 / 255, blue: 58 / 255) // #12803A
    private static let appleMusicAccent = Color(red: 250 / 255, green: 45 / 255, blue: 72 / 255) // #FA2D48
    private static let appleMusicAccentLight = Color(red: 255 / 255, green: 94 / 255, blue: 118 / 255) // #FF5E76
    private static let appleMusicAccentDeep = Color(red: 184 / 255, green: 15 / 255, blue: 46 / 255) // #B80F2E

    /// Platform accent per active signed-in platform.
    private static var monochrome: Bool {
        (UserDefaults.standard.object(forKey: "settings.platformColors") as? Bool) == false
    }

    // MARK: - 自定义主题色
    //
    // 优先级：自定义主题色（开关开且选了颜色）> 平台主题色开关
    // （关 = 黑白单色）> 当前平台色。自定义开关关时已选颜色保留不清除，
    // 回到平台色/黑白逻辑；再打开恢复已选颜色。点「恢复平台色」清掉 hex。
    // brandColors/brandCardColors 是各平台板块自己的品牌标识色，不跟随
    // 自定义色（多平台板块靠颜色区分平台），仅黑白单色时照旧压成灰阶。
    //
    // 刷新机制：与 platformColors 相同——根视图 IOSPlaybackWindow 以
    // @ObservedObject 持有 SettingsManager，customThemeColorHex 是
    // @Published，改色即触发根视图重渲染，Theme.accent 每次访问都重读
    // UserDefaults（带一层 hex 缓存避免反复解析），界面即时换色。
    static let customAccentStorageKey = "settings.customThemeColor"
    static let customAccentEnabledStorageKey = "settings.customThemeColorEnabled"

    /// 自定义主题色开关。旧存档没有这个 key：已选过颜色默认开，否则关。
    static var customAccentEnabled: Bool {
        if let stored = UserDefaults.standard.object(forKey: customAccentEnabledStorageKey) as? Bool {
            return stored
        }
        return !(UserDefaults.standard.string(forKey: customAccentStorageKey) ?? "").isEmpty
    }

    /// 上次解析的 hex 与分量缓存；accent 每帧会被读很多次，避免反复解析字符串。
    nonisolated(unsafe) private static var cachedCustomHex: String?
    nonisolated(unsafe) private static var cachedCustomComponents: (Double, Double, Double)?

    /// 自定义主题色的 RGB 分量（0…1）；未设置或存的值不合法时为 nil。
    static var customAccentComponents: (Double, Double, Double)? {
        guard customAccentEnabled else { return nil }
        let stored = UserDefaults.standard.string(forKey: customAccentStorageKey) ?? ""
        if stored == cachedCustomHex { return cachedCustomComponents }
        let parsed = LyricColor.rgba(hex: stored).map { ($0.0, $0.1, $0.2) }
        cachedCustomHex = stored
        cachedCustomComponents = parsed
        return parsed
    }

    static var hasCustomAccent: Bool { customAccentComponents != nil }

    private static func customColor(scale: Double = 1, lighten: Double = 0) -> Color? {
        guard let (r, g, b) = customAccentComponents else { return nil }
        // lighten：向白色混合的比例（渐变浅端用）；scale：整体压暗（深端用）。
        return Color(red: min(1, r * scale + (1 - r * scale) * lighten),
                     green: min(1, g * scale + (1 - g * scale) * lighten),
                     blue: min(1, b * scale + (1 - b * scale) * lighten))
    }

    static var accent: Color {
        if let custom = customColor() { return custom }
        if monochrome { return .primary }
        switch activePlatform {
        case .netease: return neteaseAccent
        case .qq: return qqAccent
        case .kugou: return kugouAccent
        case .qishui: return qishuiAccent
        case .bodian: return bodianAccent
        case .spotify: return spotifyAccent
        case .appleMusic: return appleMusicAccent
        }
    }

    static var accentDeep: Color {
        // 自定义色的深端：各分量 ×0.78，与平台色 accent→deep 的压暗幅度接近。
        if let custom = customColor(scale: 0.78) { return custom }
        if monochrome { return .primary }
        switch activePlatform {
        case .netease: return neteaseAccentDeep
        case .qq: return qqAccentDeep
        case .kugou: return kugouAccentDeep
        case .qishui: return qishuiAccentDeep
        case .bodian: return bodianAccentDeep
        case .spotify: return spotifyAccentDeep
        case .appleMusic: return appleMusicAccentDeep
        }
    }

    /// Native switch ON-track tint when monochrome mode is active: keeps the native
    /// white UISwitch thumb clearly visible in both Dark Mode and Light Mode.
    static var monochromeSwitchTint: Color {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.48, alpha: 1)
                : UIColor(white: 0.16, alpha: 1)
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? NSColor(white: 0.48, alpha: 1) : NSColor(white: 0.16, alpha: 1)
        })
        #else
        Color(white: 0.48)
        #endif
    }

    /// Foreground color (text/icon) drawn on top of a filled `Theme.accent` surface.
    static var onAccent: Color {
        // 自定义色：按相对亮度选前景，浅色（如波点黄）上用近黑、深色上用白，
        // 保证填充按钮/胶囊上的文字可读。阈值 0.35 是在 WCAG 对比度等值点
        // （≈0.18）与「饱和色习惯配白字」之间的折中。
        if let (r, g, b) = customAccentComponents {
            func linear(_ c: Double) -> Double {
                c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            return luminance > 0.35 ? Color(white: 0.08) : .white
        }
        guard monochrome else { return .white }
        #if canImport(UIKit)
        return Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.08, alpha: 1)
                : .white
        })
        #elseif canImport(AppKit)
        return Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? NSColor(white: 0.08, alpha: 1) : .white
        })
        #else
        return .white
        #endif
    }

    private static let monochromeElevatedStart: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.28, alpha: 1)
                : UIColor(white: 0.20, alpha: 1)
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? NSColor(white: 0.28, alpha: 1) : NSColor(white: 0.20, alpha: 1)
        })
        #else
        Color(white: 0.20)
        #endif
    }()

    private static let monochromeElevatedEnd: Color = {
        #if canImport(UIKit)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(white: 0.18, alpha: 1)
                : UIColor(white: 0.08, alpha: 1)
        })
        #elseif canImport(AppKit)
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? NSColor(white: 0.18, alpha: 1) : NSColor(white: 0.08, alpha: 1)
        })
        #else
        Color(white: 0.08)
        #endif
    }()

    /// 某个平台自己的主题色（浅 → 深），用于「多平台推荐」板块标题的渐变。
    /// 与安卓 `app.css` 里 `:root[data-platform=…]` 的 `--accent-light/--accent-deep` 同源。
    static func brandColors(_ platform: MusicPlatform) -> [Color] {
        if monochrome { return [monochromeElevatedStart, monochromeElevatedEnd] }
        switch platform {
        case .netease: return [neteaseAccent, neteaseAccentDeep]
        case .qq: return [qqAccentLight, qqAccentDeep]
        case .kugou: return [kugouAccentLight, kugouAccentDeep]
        case .qishui: return [qishuiAccentLight, qishuiAccentDeep]
        case .bodian: return [bodianAccentLight, bodianAccentDeep]
        case .spotify: return [spotifyAccentLight, spotifyAccentDeep]
        case .appleMusic: return [appleMusicAccentLight, appleMusicAccentDeep]
        }
    }

    /// 折叠板块标题卡片的三段渐变（浅 → 主题色 → 收尾第二色相）。
    /// 与安卓 `app.css` 里 `.home-feed-head[data-platform=…]` 的 `--c1/--c2/--c3` 同一套值。
    static func brandCardColors(_ platform: MusicPlatform) -> [Color] {
        if monochrome { return [monochromeElevatedStart, monochromeElevatedEnd, monochromeElevatedEnd] }
        switch platform {
        case .netease: return [hex(0xFF7A6A), hex(0xEC4949), hex(0xC21F2A)]
        case .qq: return [hex(0x5BE08A), hex(0x2FB86A), hex(0xBFDC4F)]
        case .kugou: return [hex(0x5AAEFF), hex(0x2C7BE5), hex(0x7B6CF6)]
        case .qishui: return [hex(0x3FD6A2), hex(0x1FA862), hex(0x0E8A55)]
        case .bodian: return [hex(0xFFD75E), hex(0xF5B81D), hex(0xC78800)]
        case .spotify: return [hex(0x4ACB76), hex(0x1DB954), hex(0x12803A)]
        case .appleMusic: return [hex(0xFF5E76), hex(0xFA2D48), hex(0xB80F2E)]
        }
    }

    private static func hex(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }

    static func brandGradient(_ platform: MusicPlatform) -> LinearGradient {
        LinearGradient(colors: brandColors(platform), startPoint: .top, endPoint: .bottom)
    }

    static var accentGradient: LinearGradient {
        // 自定义色渐变：浅端向白混合 25%，深端同 accentDeep（×0.78）。
        if let light = customColor(lighten: 0.25), let deep = customColor(scale: 0.78) {
            return LinearGradient(colors: [light, deep], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        if monochrome { return LinearGradient(colors: [monochromeElevatedStart, monochromeElevatedEnd], startPoint: .topLeading, endPoint: .bottomTrailing) }
        switch activePlatform {
        case .qq:
            return LinearGradient(colors: [qqAccentLight, qqAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .kugou:
            return LinearGradient(colors: [kugouAccentLight, kugouAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .qishui:
            return LinearGradient(colors: [qishuiAccentLight, qishuiAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .bodian:
            return LinearGradient(colors: [bodianAccentLight, bodianAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .spotify:
            return LinearGradient(colors: [spotifyAccentLight, spotifyAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .appleMusic:
            return LinearGradient(colors: [appleMusicAccentLight, appleMusicAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .netease:
            return LinearGradient(colors: [Color(red: 0.973, green: 0.357, blue: 0.357), neteaseAccentDeep], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    enum Radius {
        static let badge: CGFloat = 4
        static let small: CGFloat = 6
        static let standard: CGFloat = 8
        static let large: CGFloat = 12
        static let panel: CGFloat = 20
    }

    enum Layout {
        static let contentInset: CGFloat = 24
        static let cardSize: CGFloat = 160
        static func fittedShelfCardSize(availableWidth: CGFloat, leadingInset: CGFloat, spacing: CGFloat = 16) -> CGFloat {
            let usableWidth = availableWidth - leadingInset - spacing
            // A zero-width proposal while the split view is resizing still needs one 1pt card.
            let visibleCount = max(1, Int(ceil((usableWidth + spacing) / (cardSize + spacing))))
            return max(1, (usableWidth - CGFloat(visibleCount - 1) * spacing) / CGFloat(visibleCount))
        }
        #if os(iOS)
        /// Row height for a shelf of cover cards: artwork, one line of title
        /// and one of subtitle. Shelf titles are single-line on iOS
        /// (`shelfTitleLineLimit`), so the row carries no slack below them.
        static let coverShelfHeight: CGFloat = 206
        /// Row height for a shelf of artist cards: circular artwork, one name.
        static let artistShelfHeight: CGFloat = 160
        static let shelfTitleLineLimit = 1
        /// Top inset of a browsing page; the large navigation title already
        /// separates it from the status bar.
        static let pageTopPadding: CGFloat = 4
        #else
        /// Row height for a shelf of cover cards: artwork, then up to two lines
        /// of title and one of subtitle.
        static let coverShelfHeight: CGFloat = 226
        /// Row height for a shelf of artist cards: circular artwork, one name.
        static let artistShelfHeight: CGFloat = 196
        static let shelfTitleLineLimit = 2
        static let pageTopPadding: CGFloat = contentInset - 8
        #endif
        static let sidebarWidth: CGFloat = 220
        static let playerBarHeight: CGFloat = 56
        /// Gap between the floating player bar and the window's bottom edge.
        /// Must match the bar's own `.padding(.bottom,)` in PlayerBar.
        static let playerBarBottomMargin: CGFloat = 16
        /// Bottom inset pages need so scrolled content clears the floating bar.
        static var playerChromeClearance: CGFloat { playerBarHeight + playerBarBottomMargin }
        /// Extra breathing margin for scrollable content clearing chrome.
        static let scrollBreathingMargin: CGFloat = 8

        /// Vertical gap between the sections of a browsing page, and between a
        /// section header and its cards. iOS shows one column on a short
        /// screen, so its sections sit tighter than the desktop ones.
        #if os(iOS)
        static let sectionSpacing: CGFloat = 20
        static let sectionHeaderSpacing: CGFloat = 10
        #else
        static let sectionSpacing: CGFloat = 34
        static let sectionHeaderSpacing: CGFloat = 14
        #endif

        #if os(iOS)
        enum FloatingChrome {
            /// Total height of GlassTabBar: 56pt content + 2 * 4pt inset.
            static let tabBarHeight: CGFloat = 64
            /// Total height of legacy mini player bar: 44pt button + 2 * 4pt vertical padding.
            static let miniPlayerHeight: CGFloat = 52
            /// Spacing between mini player and tab bar in customTabInterface.
            static let barSpacing: CGFloat = 8
            /// Bottom padding under the tab bar.
            static let bottomMargin: CGFloat = 6
            /// Breathing margin ensuring content clears above the floating bars.
            static let extraPadding: CGFloat = 12

            /// Clearance needed when only the tab bar is visible.
            static var tabBarClearance: CGFloat {
                tabBarHeight + bottomMargin + extraPadding
            }

            /// Clearance needed when both mini player and tab bar are visible.
            static var fullChromeClearance: CGFloat {
                miniPlayerHeight + barSpacing + tabBarHeight + bottomMargin + extraPadding
            }
        }
        #endif
        static let minWindowWidth: CGFloat = 1020
        static let minWindowHeight: CGFloat = 640
        static let defaultWindowWidth: CGFloat = 1200
        static let defaultWindowHeight: CGFloat = 780
    }
}

/// Motion tokens (mirrors kaset's `AppAnimation`).
enum AppAnimation {
    static let quick = Animation.easeOut(duration: 0.15)
    static let standard = Animation.easeInOut(duration: 0.25)
    static let smooth = Animation.easeInOut(duration: 0.35)
    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.7)
    static let bouncy = Animation.spring(response: 0.4, dampingFraction: 0.6)
    static let snappy = Animation.spring(response: 0.25, dampingFraction: 0.8)

    static let staggerDelay = 0.04
    static let maxStaggerDelay = 0.4

    static func stagger(for index: Int) -> Double {
        min(Double(index) * staggerDelay, maxStaggerDelay)
    }
}

extension View {
    /// `scrollClipDisabled` is iOS 17 / macOS 14; older systems clip normally.
    @ViewBuilder
    func compatScrollClipDisabled() -> some View {
        if #available(iOS 17.0, macOS 14.0, *) { scrollClipDisabled() } else { self }
    }

    /// Hides the toolbar background; `toolbarBackgroundVisibility` is
    /// macOS 15+/iOS 18+, so iOS 17 falls back to `toolbarBackground`.
    @ViewBuilder
    func compatHiddenToolbarBackground() -> some View {
        #if os(macOS)
        toolbarBackgroundVisibility(.hidden, for: .automatic)
        #else
        if #available(iOS 18.0, *) {
            toolbarBackgroundVisibility(.hidden, for: .automatic)
        } else {
            toolbarBackground(.hidden, for: .navigationBar)
        }
        #endif
    }

    @ViewBuilder
    func compatInlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// 统一滚动视图顶边的边缘效果（iOS 26+）。
    ///
    /// 横屏的推荐页是左右两个独立 `ScrollView`。交给系统自动选的时候，它只给
    /// 其中一半挂了这层效果，另一半直接顶到屏幕上沿——看起来就是「右边没有顶栏」。
    /// 这里两栏都显式指定 `soft`（就是系统导航栏下面那层模糊），左右才一致。
    @ViewBuilder
    func compatSymmetricTopEdgeEffect() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    /// 竖屏保留整条磨砂，横屏使用系统原生的渐进式滚动边缘。
    func frostedNavigationBar(isWideLayout: Bool = false) -> some View {
        modifier(TopBarBackground(isWideLayout: isWideLayout))
    }

    /// 横屏顶栏：一律交给系统原生导航栏（那块玻璃由系统自己画），不再自建渐隐层；
    /// 内容滚到顶栏下面时用 `soft` 边缘效果，和「推荐」页两栏完全一致。
    /// 竖屏原样返回，不改任何默认样式。
    func progressiveTopBarInLandscape() -> some View {
        modifier(LandscapeTopEdgeEffect())
    }

    /// Glass background with a graceful material fallback on macOS 15.
    @ViewBuilder
    func compatGlass(interactive: Bool = false, in shape: some Shape) -> some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
        #elseif os(iOS)
        if #available(iOS 26.0, *) {
            self.appGlassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self.appMaterial(.ultraThinMaterial, in: shape)
        }
        #else
        self.background(.ultraThinMaterial, in: shape)
        #endif
    }
}

/// 横屏标记：由 `IOSMainWindow` 在窗口方向变化时写进环境，供顶栏决定要不要
/// 换成渐进模糊。
private struct LandscapeWindowKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isLandscapeWindow: Bool {
        get { self[LandscapeWindowKey.self] }
        set { self[LandscapeWindowKey.self] = newValue }
    }
}

/// 顶部一层向下渐隐的磨砂，代替不透明顶栏。和 Android 端
/// `#page::before` 的遮罩同一种做法：顶部最实，到 `fadeStart` 开始变透明。
/// 每页自己的底色（和窗口/inner 内容一致），顶栏渐变吃它才不会出现色差。
private struct PageBaseColorKey: EnvironmentKey {
    #if os(iOS)
    static let defaultValue = Color(uiColor: .systemBackground)
    #else
    static let defaultValue = Platform.windowBackgroundColor
    #endif
}

extension EnvironmentValues {
    var pageBaseColor: Color {
        get { self[PageBaseColorKey.self] }
        set { self[PageBaseColorKey.self] = newValue }
    }
}

/// 横屏下给页面里的滚动视图统一指定系统边缘效果（就是导航栏下面那层模糊）。
/// 只在横屏生效：竖屏保持系统默认，不插手。
private struct LandscapeTopEdgeEffect: ViewModifier {
    @Environment(\.isLandscapeWindow) private var isLandscape

    func body(content: Content) -> some View {
        if isLandscape {
            content.compatSymmetricTopEdgeEffect()
        } else {
            content
        }
    }
}

private struct TopBarBackground: ViewModifier {
    @AppStorage("customGlass") private var customGlass = false
    let isWideLayout: Bool
    @Environment(\.isLandscapeWindow) private var isLandscapeWindow

    func body(content: Content) -> some View {
        #if os(iOS)
        let isLandscape = isLandscapeWindow || isWideLayout
        if isLandscape {
            content
                .toolbarBackground(.hidden, for: .navigationBar)
                .compatSymmetricTopEdgeEffect()
        } else if customGlass {
            content
                .toolbarBackground(.hidden, for: .navigationBar)
                .overlay(alignment: .top) {
                    AnyuGlassSurface(shape: Rectangle())
                        .frame(height: 44)
                        .offset(y: -44)
                }
        } else {
            content
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        }
        #else
        content
        #endif
    }
}

// MARK: - Anyu .liquid-glass (src/index.css)
#if os(iOS)
enum CustomGlassStrength {
    static let key = "customGlassStrength"
    static let original = 0.12
}
/// 用遮罩控制固定磨砂材质的覆盖率，避免系统模糊动画在低档位跳变。
private struct AnyuBackdrop: UIViewRepresentable {
    let coverage: Double

    final class Backdrop: UIVisualEffectView {
        private let coverageMask = UIView()
        var coverage: CGFloat = 0 {
            didSet {
                isHidden = coverage == 0
                if coverage != oldValue || mask == nil { updateMask() }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if coverageMask.frame != bounds { updateMask() }
        }

        private func updateMask() {
            coverageMask.frame = bounds
            coverageMask.backgroundColor = UIColor.black.withAlphaComponent(coverage)
            // UIVisualEffectView 会复制遮罩，尺寸或覆盖率变化时需重新赋值。
            mask = coverageMask
        }
    }

    func makeUIView(context: Context) -> Backdrop {
        let view = Backdrop(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        view.isUserInteractionEnabled = false
        view.coverage = CGFloat(coverage)
        return view
    }

    func updateUIView(_ view: Backdrop, context: Context) {
        view.coverage = CGFloat(coverage)
    }
}

struct AnyuGlassSurface<S: Shape>: View {
    let shape: S
    var tint: Color? = nil
    var minimumStrength = 0.0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @AppStorage(CustomGlassStrength.key) private var strength = CustomGlassStrength.original

    var body: some View {
        let value = reduceTransparency ? 1.0 : min(1, max(minimumStrength, strength))
        // 实色层覆盖 v² 后，磨砂层实际占 (1-v²) × v/(1+v) = v(1-v)。
        // 两层合计恰好是 v，原背景始终保留 1-v，两个端点也沿用同一公式。
        let fill = value * value
        ZStack {
            AnyuBackdrop(coverage: value / (1 + value))

            Color(uiColor: .secondarySystemBackground)
                .overlay { if let tint { tint.opacity(0.72) } }
                .compositingGroup()
                .opacity(fill)
            // 裁掉描边外半圈，保留 1.4pt 内描边。
            shape.stroke(LinearGradient(colors: [0.45, 0.15, 0, 0, 0.15, 0.45].map {
                Color.white.opacity($0 * value)
            }, startPoint: .top, endPoint: .bottom), lineWidth: 2.8)
            shape.stroke(Color.white.opacity(0.10 * value), lineWidth: 1)
                .offset(y: 1).mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
        }
        .clipShape(shape)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ReadableGlassPanel: ViewModifier {
    @AppStorage("customGlass") private var customGlass = false

    func body(content: Content) -> some View {
        if customGlass {
            content.padding(12)
                .background {
                    AnyuGlassSurface(shape: RoundedRectangle(cornerRadius: 24, style: .continuous),
                                     minimumStrength: 0.82)
                }
        } else {
            content
        }
    }
}

/// 用整张面板的背景承载磨砂，避免在系统面板内再嵌一张玻璃卡片。
struct ReadableGlassSheet: ViewModifier {
    @AppStorage("customGlass") private var customGlass = false

    @ViewBuilder private var surface: some View {
        AnyuGlassSurface(shape: RoundedRectangle(cornerRadius: 28, style: .continuous),
                         minimumStrength: 0.82)
    }

    @ViewBuilder func body(content: Content) -> some View {
        if customGlass {
            if #available(iOS 16.4, *) {
                content.presentationCornerRadius(28)
                    .presentationBackground { surface }
            } else {
                content.background { surface.ignoresSafeArea() }
            }
        } else {
            content
        }
    }
}

@available(iOS 26.0, *)
private struct AppGlassEffect<S: Shape>: ViewModifier {
    let glass: Glass
    let shape: S
    let tint: Color?
    @AppStorage("customGlass") private var customGlass = false

    func body(content: Content) -> some View {
        if customGlass {
            content.background { AnyuGlassSurface(shape: shape, tint: tint) }
        } else {
            content.glassEffect(glass, in: shape)
        }
    }
}

extension View {
    @available(iOS 26.0, *)
    func appGlassEffect(_ glass: Glass, in shape: some Shape, tint: Color? = nil) -> some View {
        modifier(AppGlassEffect(glass: glass, shape: shape, tint: tint))
    }
}
#endif

private struct AppMaterialModifier<Style: ShapeStyle, S: Shape>: ViewModifier {
    let style: Style
    let shape: S
    let tint: Color?
    #if os(iOS)
    @AppStorage("customGlass") private var customGlass = false
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if customGlass {
            content.background { AnyuGlassSurface(shape: shape, tint: tint) }
        } else {
            content.background(style, in: shape)
        }
        #else
        content.background(style, in: shape)
        #endif
    }
}

extension View {
    func appMaterial(_ style: some ShapeStyle, in shape: some Shape, tint: Color? = nil) -> some View {
        modifier(AppMaterialModifier(style: style, shape: shape, tint: tint))
    }
}
