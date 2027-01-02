import SwiftUI

/// 推荐页的「多平台推荐」板块组：用户开启的平台各整块一块。
///
/// 开关与顺序存在 `homeFeedBlocks` / `homeFeedOrder`（与安卓端同一套键），
/// 因此在设置页改动后这里不需要额外通知，`@AppStorage` 自带刷新。
///
/// 每个平台板块都是把该平台推荐页的内容整块搬过来（用 `embedded` 版首页渲染）。
/// 平台推荐内容的可折叠标题（多平台块与平台自己的推荐页共用）。
///
/// 样式对齐账号管理那张彩色卡片：圆角渐变底 + 平台名 + 右侧白色圆形折叠按钮。
/// 整行可点，避免只能戳右侧小圆钮。
struct HomeFeedBlockHeader: View {
    let platform: MusicPlatform
    let headerBar: Bool
    let isCollapsed: Bool
    let onToggle: () -> Void

    var body: some View {
        if headerBar {
            barHeader
        } else {
            // 大号标题形态：不可折叠（点它没有中间状态可切换），
            // 渐变方向和卡片一致，字号取 30/重体，与安卓 `.home-feed-title h2` 对齐。
            Text(platform.displayName)
                .font(.system(size: 30, weight: .heavy))
                .foregroundStyle(
                    LinearGradient(colors: Theme.brandCardColors(platform),
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .lineLimit(1)
                .padding(.horizontal, Theme.Layout.contentInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var barHeader: some View {
        HStack(spacing: 12) {
            Text(platform.displayName)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer(minLength: 6)

            ZStack {
                Circle().fill(.white)
                // 同一枚箭头转 90°，比换 SF Symbol 的瞬切顺滑。
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Theme.brandCardColors(platform)[1])
                    .rotationEffect(.degrees(isCollapsed ? -90 : 0))
                    .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isCollapsed)
            }
            .frame(width: 36, height: 36)
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: Theme.brandCardColors(platform),
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .padding(.horizontal, Theme.Layout.contentInset)
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onTapGesture {
            AppTouchFeedback.perform()
            onToggle()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(platform.displayName)
        .accessibilityHint(isCollapsed ? "展开" : "折叠")
        // 折叠后这一行是板块里唯一的子视图，不撑满宽度会被 LazyVStack 居中；
        // 撑满并左对齐，折叠/展开时卡片都停在原位。
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct HomeFeedBlocksShelf: View {
    @EnvironmentObject private var account: AccountStore
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""
    @AppStorage(HomeFeedBlock.orderKey) private var homeFeedOrder = HomeFeedBlock.defaultOrder
    /// 折叠状态只在本页生命周期内有效：重新进入推荐页恢复全部展开。
    @State private var collapsed: Set<HomeFeedBlock> = []
    @State private var selectedPlatform: HomeFeedBlock?
    @AppStorage(HomeFeedGrouping.storageKey) private var storedGrouping = ""

    private var grouping: HomeFeedGrouping {
        .resolved(storedGrouping)
    }

    private var enabled: Set<HomeFeedBlock> {
        HomeFeedBlock.sanitized(homeFeedBlocks, active: account.activePlatform)
    }

    private var ordered: [HomeFeedBlock] {
        HomeFeedBlock.order(homeFeedOrder).filter(enabled.contains)
    }

    var body: some View {
        Group {
            if grouping == .horizontal,
               let active = ordered.first(where: { $0 == selectedPlatform }) ?? ordered.first {
                let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
                let tabs = DiscoveryPlatformTabs(platforms: ordered.map(\.platform), selected: active.platform, label: "推荐平台") {
                    selectedPlatform = HomeFeedBlock(rawValue: $0.rawValue)
                }
                let scroll = ScrollView {
                    VStack(spacing: 0) {
                        embeddedHome(active.platform)
                        PlayerClearanceSpacer()
                    }
                }
                .id(active)
                if isIOS26 {
                    // 仅限 iOS 26.x：用 safeAreaInset 保持 ScrollView 贴合导航栏；iOS 27+ 保持原样不动。
                    scroll
                        .safeAreaInset(edge: .top, spacing: 0) { tabs }
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.large)
                        #endif
                } else {
                    VStack(spacing: 0) {
                        tabs
                        scroll
                    }
                }
            } else {
                ScrollView {
                    ForEach(ordered) { block in
                        platformShelf(block)
                    }
                    // Only the end of the merged scroll content clears the floating player.
                    PlayerClearanceSpacer()
                }
            }
        }
        .navigationTitle("推荐")
    }

    // MARK: 平台推荐

    @ViewBuilder
    private func platformShelf(_ block: HomeFeedBlock) -> some View {
        let headerBarEnabled = grouping == .fullScreen
        let header = HomeFeedBlockHeader(
            platform: block.platform,
            headerBar: headerBarEnabled,
            isCollapsed: collapsed.contains(block)
        ) { toggleCollapsed(block) }

        let isCollapsed = headerBarEnabled && collapsed.contains(block)
        // 始终是同一个 VStack：折叠只把内容换成空，展开/收起共用一条过渡，
        // 不会因为分支切换丢掉动画（原来折叠后整块换成 header 是瞬切）。
        VStack(alignment: .leading, spacing: headerBarEnabled ? Theme.Layout.sectionSpacing : 10) {
            header
            if !isCollapsed {
                // 整块搬：该平台推荐页的内容（内嵌版首页，不含自己的滚动容器与导航栏）。
                embeddedHome(block.platform)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)),
                        removal: .opacity
                    ))
            }
        }
        .animation(Self.collapseAnimation, value: isCollapsed)
    }

    /// 折叠/展开的过渡：弹簧偏阻尼，收起时不回弹过头，展开时带一点跟手。
    private static let collapseAnimation = Animation.spring(response: 0.36, dampingFraction: 0.9)

    private func toggleCollapsed(_ block: HomeFeedBlock) {
        withAnimation(Self.collapseAnimation) {
            if collapsed.contains(block) { collapsed.remove(block) } else { collapsed.insert(block) }
        }
    }

    @ViewBuilder
    private func embeddedHome(_ platform: MusicPlatform) -> some View {
        switch platform {
        case .qq: QQHomeView(embedded: true)
        case .kugou: KugouHomeView(embedded: true)
        case .qishui: QishuiHomeView(embedded: true)
        case .bodian: BodianHomeView(embedded: true)
        case .spotify: SpotifyHomeView(embedded: true)
        case .appleMusic: AppleMusicHomeView(embedded: true)
        // 当前平台不是网易云时，这一块必须按网易云取数（else 会渲染成激活平台的推荐页）。
        case .netease: HomeView(embedded: true, neteaseOnly: account.activePlatform != .netease)
        }
    }

}

struct DiscoveryPlatformTabs: View {
    let platforms: [MusicPlatform]
    let selected: MusicPlatform
    let label: String
    let select: (MusicPlatform) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(platforms) { platform in
                let active = platform == selected
                Button { select(platform) } label: {
                    Text(platform.shortBadge)
                        .font(.system(size: 14, weight: active ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .foregroundStyle(active ? .white : .secondary)
                        .background(active ? Theme.brandCardColors(platform)[1] : Color.primary.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}
