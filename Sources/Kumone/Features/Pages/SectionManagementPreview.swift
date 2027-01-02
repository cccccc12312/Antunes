#if os(iOS)
import SwiftUI

/// 板块管理「模拟预览」：以非壁纸的干净系统浅/深底色，实时模拟当前配置下
/// 底栏、推荐页板块、我的音乐板块、右上角功能四块区域的真实排布样式。
struct SectionManagementPreviewCard: View {
    enum Area: String, CaseIterable, Identifiable {
        case dock = "底栏"
        case recommend = "推荐页"
        case library = "我的音乐"
        case topRight = "右上角"

        var id: String { rawValue }
    }

    let area: Area

    var dockStyleRaw: String = "sections"
    var showsTabLabels: Bool = false
    var iconWeight: String = "thin"
    var lyricAlignment: String = "center"
    var enabledTabs: [(key: String, title: String, icon: String)] = []
    var miniPlayerProgressEnabled: Bool = false
    var miniPlayerTrackButtonsEnabled: Bool = true
    var miniPlayerLyricsEnabled: Bool = false

    var homeFeedGrouping: HomeFeedGrouping = .horizontal
    var enabledFeedPlatforms: [HomeFeedBlock] = []

    var enabledLibraryRows: [(key: String, title: String, icon: String)] = []

    var showQuickAccount: Bool = true
    var showQuickMessages: Bool = true
    var showQuickSearch: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(uiColor: .systemBackground) : Color(uiColor: .systemGroupedBackground)
    }

    private var cardSurface: Color {
        colorScheme == .dark ? Color(uiColor: .secondarySystemGroupedBackground) : Color(uiColor: .systemBackground)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(canvasBackground)
            previewContent
                .padding(14)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
        )
        .padding(.vertical, 4)
        .moveDisabled(true)
    }

    @ViewBuilder
    private var previewContent: some View {
        switch area {
        case .dock:
            dockPreview
        case .recommend:
            recommendPreview
        case .library:
            libraryPreview
        case .topRight:
            topRightPreview
        }
    }

    // MARK: - 1. 底栏预览

    private var dockPreview: some View {
        VStack(spacing: 10) {
            if dockStyleRaw == "vertical" {
                HStack(alignment: .bottom, spacing: 10) {
                    miniPlayerCapsule(solid: false)
                    VStack(spacing: 8) {
                        ForEach(enabledTabs, id: \.key) { item in
                            Image(systemName: item.icon)
                                .font(.system(size: 14, weight: iconWeight == "bold" ? .bold : .regular))
                                .foregroundStyle(item.key == enabledTabs.last?.key ? Theme.accent : .primary)
                                .frame(width: 30, height: 30)
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 6)
                    .background(cardSurface, in: Capsule())
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                }
            } else if dockStyleRaw == "dual" {
                VStack(spacing: 8) {
                    miniPlayerCapsule(solid: false, titlePrefix: "主 · ")
                    miniPlayerCapsule(solid: false, titlePrefix: "副 · ")
                }
            } else if dockStyleRaw == "solid" {
                VStack(spacing: 0) {
                    miniPlayerCapsule(solid: true)
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                        .padding(.bottom, 6)
                    Divider()
                    HStack(spacing: 0) {
                        ForEach(enabledTabs, id: \.key) { item in
                            let selected = item.key == enabledTabs.last?.key
                            VStack(spacing: 2) {
                                Image(systemName: selected ? filledSymbol(item.icon) : item.icon)
                                    .font(.system(size: 17, weight: iconWeight == "bold" ? .bold : .regular))
                                if showsTabLabels {
                                    Text(item.title)
                                        .font(.system(size: 9, weight: .medium))
                                }
                            }
                            .foregroundStyle(selected ? Theme.accent : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                    }
                }
                .background(cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                // 仅板块底栏 / 歌词底栏 / Safari底栏
                miniPlayerCapsule(solid: false)
                if dockStyleRaw == "lyrics" {
                    HStack(spacing: 8) {
                        HStack {
                            if lyricAlignment == "center" || lyricAlignment == "right" { Spacer(minLength: 0) }
                            Text("我遇见谁 会有怎样的对白")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if lyricAlignment == "center" || lyricAlignment == "left" { Spacer(minLength: 0) }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(cardSurface, in: Capsule())
                        .shadow(color: .black.opacity(0.06), radius: 5, y: 2)

                        Circle()
                            .fill(cardSurface)
                            .frame(width: 44, height: 44)
                            .overlay(
                                Image(systemName: "person.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                            )
                            .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
                    }
                } else {
                    let showLabels = dockStyleRaw == "safari" ? true : showsTabLabels
                    HStack(spacing: 0) {
                        ForEach(enabledTabs, id: \.key) { item in
                            let selected = item.key == enabledTabs.last?.key
                            VStack(spacing: 2) {
                                Image(systemName: selected ? filledSymbol(item.icon) : item.icon)
                                    .font(.system(size: 17, weight: iconWeight == "bold" ? .bold : .regular))
                                if showLabels {
                                    Text(item.title)
                                        .font(.system(size: 9, weight: .medium))
                                }
                            }
                            .foregroundStyle(selected ? Theme.accent : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background {
                                if selected {
                                    Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07))
                                }
                            }
                        }
                    }
                    .padding(4)
                    .background(cardSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                }
            }
        }
    }

    private func miniPlayerCapsule(solid: Bool, titlePrefix: String = "") -> some View {
        let radius: CGFloat = solid ? 12 : 24
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let primaryText = miniPlayerLyricsEnabled
            ? "\(titlePrefix)我遇见谁 会有怎样的对白"
            : "\(titlePrefix)遇见"
        let secondaryText = miniPlayerLyricsEnabled
            ? "遇见 · 孙燕姿 · The Moment"
            : "孙燕姿 · The Moment"
        let isSafari = dockStyleRaw == "safari"
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: solid ? 7 : 6, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.94, green: 0.72, blue: 0.52), Color(red: 0.72, green: 0.45, blue: 0.36)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 30, height: 30)
                .overlay(
                    Text("遇")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(primaryText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(secondaryText)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                if miniPlayerTrackButtonsEnabled {
                    Image(systemName: "backward.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Image(systemName: "play.fill").font(.system(size: 13, weight: .bold)).foregroundStyle(.primary)
                if miniPlayerTrackButtonsEnabled {
                    Image(systemName: "forward.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if !isSafari {
                    Image(systemName: "list.bullet").font(.system(size: 11, weight: .semibold)).foregroundStyle(.primary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            ZStack(alignment: .leading) {
                shape.fill(cardSurface)
                if miniPlayerProgressEnabled {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Theme.accent.opacity(colorScheme == .dark ? 0.24 : 0.16))
                            .frame(width: geo.size.width * 0.42)
                    }
                    .clipShape(shape)
                }
            }
        }
        .overlay(shape.strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5))
    }

    private func filledSymbol(_ name: String) -> String {
        switch name {
        case "house": return "house.fill"
        case "square.grid.2x2": return "square.grid.2x2.fill"
        case "person": return "person.fill"
        default: return name
        }
    }

    // MARK: - 2. 推荐页板块预览

    private var recommendPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("推荐")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)

            if homeFeedGrouping == .fullScreen {
                VStack(spacing: 8) {
                    ForEach(enabledFeedPlatforms, id: \.self) { block in
                        HStack {
                            Text(platformLongName(block))
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                            Spacer()
                            Circle()
                                .fill(.white)
                                .frame(width: 24, height: 24)
                                .overlay(
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(platformGradient(block).last ?? Theme.accent)
                                )
                        }
                        .padding(.leading, 16)
                        .padding(.trailing, 8)
                        .frame(height: 38)
                        .background(
                            LinearGradient(colors: platformGradient(block), startPoint: .leading, endPoint: .trailing),
                            in: Capsule()
                        )
                    }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(enabledFeedPlatforms.enumerated()), id: \.element) { idx, block in
                            let selected = idx == 0
                            Text(platformShortName(block))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(selected ? .white : .secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    Capsule().fill(selected ? Theme.accent : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                                )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func platformLongName(_ block: HomeFeedBlock) -> String {
        switch block {
        case .netease: return String(localized: "网易云音乐", bundle: AppLanguage.bundle)
        case .qq: return String(localized: "QQ 音乐", bundle: AppLanguage.bundle)
        case .kugou: return String(localized: "酷狗音乐", bundle: AppLanguage.bundle)
        case .qishui: return String(localized: "汽水音乐", bundle: AppLanguage.bundle)
        case .bodian: return String(localized: "波点音乐", bundle: AppLanguage.bundle)
        case .spotify: return "Spotify"
        case .appleMusic: return "Apple Music"
        }
    }

    private func platformShortName(_ block: HomeFeedBlock) -> String {
        switch block {
        case .netease: return String(localized: "网易云", bundle: AppLanguage.bundle)
        case .qq: return String(localized: "QQ 音乐", bundle: AppLanguage.bundle)
        case .kugou: return String(localized: "酷狗", bundle: AppLanguage.bundle)
        case .qishui: return String(localized: "汽水", bundle: AppLanguage.bundle)
        case .bodian: return String(localized: "波点", bundle: AppLanguage.bundle)
        case .spotify: return "Spotify"
        case .appleMusic: return "Apple Music"
        }
    }

    private func platformGradient(_ block: HomeFeedBlock) -> [Color] {
        switch block {
        case .netease: return [Color(red: 0.98, green: 0.42, blue: 0.40), Color(red: 0.80, green: 0.11, blue: 0.18)]
        case .qq: return [Color(red: 0.25, green: 0.82, blue: 0.49), Color(red: 0.62, green: 0.82, blue: 0.22)]
        case .kugou: return [Color(red: 0.30, green: 0.62, blue: 0.98), Color(red: 0.48, green: 0.42, blue: 0.92)]
        case .qishui: return [Color(red: 0.22, green: 0.80, blue: 0.56), Color(red: 0.06, green: 0.58, blue: 0.38)]
        case .bodian: return [Color(red: 0.98, green: 0.80, blue: 0.28), Color(red: 0.78, green: 0.54, blue: 0.06)]
        case .spotify: return [Color(red: 0.29, green: 0.80, blue: 0.46), Color(red: 0.07, green: 0.50, blue: 0.23)]
        case .appleMusic: return [Color(red: 1.0, green: 0.37, blue: 0.46), Color(red: 0.72, green: 0.06, blue: 0.18)]
        }
    }

    // MARK: - 3. 我的音乐板块预览

    private var libraryPreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("我的音乐")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                if enabledLibraryRows.isEmpty {
                    Text("已全部关闭")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                } else {
                    ForEach(Array(enabledLibraryRows.enumerated()), id: \.element.key) { idx, row in
                        HStack(spacing: 12) {
                            Image(systemName: row.icon)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 22)
                            Text(row.title)
                                .font(.system(size: 14))
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        if idx + 1 < enabledLibraryRows.count {
                            Divider().padding(.leading, 48)
                        }
                    }
                }
            }
            .background(cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    // MARK: - 4. 右上角功能预览

    private var topRightPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Spacer()
                HStack(spacing: 14) {
                    if showQuickAccount {
                        Image(systemName: "person.2")
                    }
                    if showQuickMessages {
                        Image(systemName: "bubble.left.and.bubble.right")
                    }
                    if showQuickSearch {
                        Image(systemName: "magnifyingglass")
                    }
                    Image(systemName: "gearshape")
                }
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(cardSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5))
            }

            Text("我的")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.primary)

            HStack(spacing: 12) {
                Circle()
                    .fill(Theme.accent.opacity(0.18))
                    .frame(width: 42, height: 42)
                    .overlay(Image(systemName: "person.fill").foregroundStyle(Theme.accent))
                VStack(alignment: .leading, spacing: 2) {
                    Text("我的账号")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("非壁纸状态下的顶栏与主页样式")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            .background(cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}
#endif
