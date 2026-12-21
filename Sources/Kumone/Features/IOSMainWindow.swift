import Combine
import SwiftUI

#if os(iOS)
public struct IOSMainWindow: View {
    @ObservedObject private var decks = DualPlayback.shared
    public init() {}
    public var body: some View { IOSPlaybackWindow(player: decks.focused) }
}

private struct IOSPlaybackWindow: View {
    @ObservedObject var player: PlayerService
    init(player: PlayerService) { self.player = player }
    @AppStorage("dualPlayerBar") private var dualBar = false
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var settings = SettingsManager.shared
    @AppStorage("tabBarShowsLabels") private var showsTabBarLabels = false
    @ObservedObject private var toasts = ToastCenter.shared
    @StateObject private var artworkStore = NowPlayingArtworkStore()
    @State private var safariInline: Bool?
    @AppStorage("customGlass") private var customGlass = false
    @State private var customSafariCollapsed = false
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.scenePhase) private var scenePhase

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    @Environment(\.accessibilityReduceMotion) private var reduceTabMotion
    @State private var departingTab: IOSTab?
    @State private var slideRevision = 0
    @State private var selectedTab: IOSTab = .home
    @AppStorage("bottomBarIconWeight") private var bottomBarIconWeight = "thin"
    @AppStorage("bottomBarLyrics") private var lyricsOpen = true
    @AppStorage("safariTabBar") private var safariTabBar = false
    @AppStorage("verticalTabBar") private var verticalTabBar = false
    @AppStorage("tabOrder") private var tabOrder = "home,explore,fm,search,library"
    @AppStorage("startTab") private var startTab = "library"

    /// Returning from the lock screen every few minutes must not rescan

    /// every download and playlist each time.

    @State private var lastForegroundRefresh: Date?
    @Environment(\.verticalSizeClass) private var windowVerticalSizeClass
    @State private var interfaceSize: CGSize = .zero
    /// 迷你播放条矩形（屏幕坐标系），横屏封面与文字块都要用。
    @State private var miniPlayerFrame: CGRect?
    /// 冷启动首帧只构建当前板块的页面。原来五个页面在首帧全部建成（各有自己的
    /// NavigationStack + 列表），首帧提交被拖到一秒级，期间只剩底色 —— 就是
    /// 「偶发冷启动全白屏」。其余页面在第一次被切到时再建。
    /// 已经完成过首帧布局的页面（`onAppear` 记一笔）。
    /// 屏幕上真正露出来的那个板块。它只在目标页面**画出来之后**才跟过去，
    /// 所以新板块还在建的那几十毫秒里，屏幕上是上一个板块，而不是它不透明的
    /// 底色（「切到某板块先白一下」的来源）。
    /// 界面尺寸只用来选横/竖布局与播放条宽度。**不能**把内容放进 `GeometryReader`
    /// 里：冷启动第一趟布局 `geo.size` 可能是 0，那一帧所有页面都是 0×0，整屏只剩
    /// 页面底色 —— 表现就是「偶发冷启动全白屏」。改成内容照常铺满、尺寸用偏好值补入。
    /// 底栏两颗胶囊共用的玻璃容器命名空间：靠得够近时玻璃会连成一片。
    @Namespace private var barGlass
    @State private var showLogin = false
    @State private var showSettings = false
    @State private var homePath: [Destination] = []
    @State private var explorePath: [Destination] = []
    @State private var fmPath: [Destination] = []
    @State private var searchPath: [Destination] = []
    /// 进入搜索板块之前停留的板块，用于搜索页的关闭按钮。
    @State private var previousTab: IOSTab = .home
    @State private var libraryPath: [Destination] = []
    @State private var iPadPath: [Destination] = []

    var body: some View {
        gatedBody
            .onChange(of: dualBar) { DualPlayback.shared.configure($0) }
            .onChange(of: ObjectIdentifier(player)) { _ in
                artworkStore.follow(player)
                player.startsWithCurrentOfficial = followsCurrentOfficial
            }
            .background(TouchFeedbackHost())
            .modifier(FavoriteDestinationPresenter(enabled: !player.showNowPlaying))
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            .environment(\.dynamicTypeSize, settings.uiDynamicTypeSize)
    }

    private var gatedBody: some View {
        presentationRoot
            .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openDestination(.downloaded) }, enabled: !player.showNowPlaying))
            .modifier(MeteredDownloadAlert(enabled: !player.showNowPlaying))
            .environmentObject(player)
            .environmentObject(account)
            .environmentObject(settings)
            .environmentObject(toasts)
            .environmentObject(artworkStore)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearance.colorScheme)
            .environment(\.dynamicTypeSize, settings.uiDynamicTypeSize)
            .environment(\.openLogin, { showLogin = true })
            .environment(\.presentSettingsSheet, { showSettings = true })
            .environment(\.openSearch, openSearch)
            .environment(\.closeSearch, closeSearch)
            .environment(\.openDestination, openDestination)
            .modifier(PlaybackLifecycle())
            .onAppear {
                applyStartupTab()
                if !usesIPadSidebar { player.startsWithCurrentOfficial = followsCurrentOfficial }
            }
            .onChange(of: followsCurrentOfficial) { value in
                if !usesIPadSidebar { player.startsWithCurrentOfficial = value }
            }
            .onChange(of: selectedTab) { tab in
                if tab != .search { previousTab = tab }
            }
            .onChange(of: account.authenticatedAccountID) { _ in
                homePath.removeAll()
                explorePath.removeAll()
                fmPath.removeAll()
                searchPath.removeAll()
                libraryPath.removeAll()
                iPadPath.removeAll()
            }
            .onChange(of: settings.homeSectionVisibility) { _ in ensureVisibleTab() }
            .onChange(of: tabOrder) { _ in ensureVisibleTab() }
            .task(priority: .utility) {
                // 先让首帧提交，再去做下载扫描/账号恢复：这两件事占主线程，
                // 放在首帧之前就是那段「全白」的直接来源。
                await Task.yield()
                await DownloadManager.shared.start()
                await account.bootstrap()
            }
            .task(id: scenePhase == .active ? account.offlineScope : nil) {
                guard scenePhase == .active, let scope = account.offlineScope, scope != "guest" else { return }
                while !Task.isCancelled {
                    await account.refreshActiveNickname()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .onChange(of: scenePhase) { phase in
                guard phase == .active else { return }
                // 这里**不再**重写 window.backgroundColor：那会让整窗失效、底栏玻璃
                // 重采样，而它恰好发生在切回前台的那一帧，是「偶发白屏」的直接嫌疑。
                // 底色现在由 `presentationRoot` 最外层的不透明层负责，与窗口无关。
                if let last = lastForegroundRefresh, Date().timeIntervalSince(last) < 300 { return }
                lastForegroundRefresh = Date()
                Task {
                    await DownloadManager.shared.refreshLibrary()
                    if DownloadManager.shared.network.connected { await account.refreshLibrary() }
                }
            }
            .task(id: settings.showMainWindowAmbientBackground) {
                artworkStore.setArtworkNeeded(settings.showMainWindowAmbientBackground)
            }
            // Presented here rather than from the Library tab or the iPad
            // sidebar: a sheet hosted inside the tab view is re-hosted when
            // the tabs update, which reset its navigation (#191 review).
            .modifier(StartupUpdateCheck(canPresent: !showSettings && !showLogin))
            .sheet(isPresented: $showSettings) {
                // Outside the modifiers above, so hand the sheet the same
                // environment the rest of the app gets.
                SettingsSheet(
                    titleDisplayMode: UIDevice.current.userInterfaceIdiom == .pad ? .inline : .automatic
                )
                .environmentObject(player)
                .environmentObject(account)
                .environmentObject(settings)
                .environmentObject(toasts)
                .environmentObject(artworkStore)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearance.colorScheme)
                .environment(\.openLogin, { showLogin = true })
                .environment(\.openDestination, openDestination)
            }
            .sheet(isPresented: $showLogin) {
                LoginSheet()
                    .environmentObject(account)
                    .environmentObject(toasts)
            }
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if let toast = toasts.current {
                        ToastView(toast: toast)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if player.miniPlayerTrack == nil {
                        PlaybackHandoffBanner()
                    }
                }
                .padding(.top, 8)
                .animation(.spring(duration: 0.3), value: toasts.current)
                .animation(player.activeQishuiScene == nil ? .spring(duration: 0.35) : nil, value: player.miniPlayerTrack != nil)
            }
    }

    @StateObject private var wallpaperPlayer = WallpaperMoviePlayer()
    // 壁纸要铺到各个板块页，所以 @AppStorage 提到这一层（page() 在这里铺底色）
    @AppStorage("libraryGlass") private var libraryGlassOn = false
    @AppStorage("libraryWallpaper") private var libraryWallpaper = Data()
    @AppStorage("libraryWallpaperLandscape") private var libraryWallpaperLandscape = Data()
    @AppStorage("libraryWallpaperAllTabs") private var libraryWallpaperAllTabs = false

    private var presentationRoot: some View {
        // 最外层永远先铺一页不透明底色：无论是板块页、播放页的
        // `.presentationBackground(.clear)`，还是从后台回来时几何尺寸短暂为 0，
        // 露出来的都是页面同色，而不是窗口的默认白（残留「偶发白屏」的来源）。
        ZStack {
            pageBackground(activeTab)
                .ignoresSafeArea()
            presentationContent
        }
    }

    @ViewBuilder
    private var presentationContent: some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            if #available(iOS 26.0, *) {
                zoomNowPlayingRoot
            } else {
                // 旧系统全屏 cover 拖动时可能移除下层主页。让主页一直留在原位，
                // 只移动独立覆盖层，按完整窗口高度退出，避免改变底层布局。
                appContent
                    .allowsHitTesting(!player.showNowPlaying)
                    .accessibilityHidden(player.showNowPlaying)
                    .overlay {
                        GeometryReader { geometry in
                            ZStack {
                                if player.showNowPlaying {
                                    nowPlayingPresentation(usesSystemInteractiveDismissal: false)
                                        .environment(\.colorScheme, .dark)
                                        .transition(reduceTabMotion ? .opacity : .offset(
                                            y: geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom
                                        ))
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .animation(reduceTabMotion ? nil : NowPlayingPresentationMetrics.presentationAnimation,
                                       value: player.showNowPlaying)
                        }
                        .allowsHitTesting(player.showNowPlaying)
                    }
            }
        } else {
            systemNowPlayingRoot(usesSystemInteractiveDismissal: true)
        }
    }

    private func systemNowPlayingRoot(usesSystemInteractiveDismissal: Bool) -> some View {
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                systemNowPlayingPresentation(
                    usesSystemInteractiveDismissal: usesSystemInteractiveDismissal
                )
            }
    }

    @available(iOS 18.0, *)
    private var zoomNowPlayingRoot: some View {
        appContent
            .fullScreenCover(isPresented: $player.showNowPlaying) {
                systemNowPlayingPresentation(usesSystemInteractiveDismissal: true)
                    .navigationTransition(
                        .zoom(
                            sourceID: NowPlayingTransitionID.surface,
                            in: nowPlayingTransition
                        )
                    )
            }
    }

    @ViewBuilder
    private func systemNowPlayingPresentation(usesSystemInteractiveDismissal: Bool) -> some View {
        // 透明盖层只在 iOS 26 上成立。18–25 走的是 zoom 过渡，交互下滑退出时
        // 盖层容器里没有可画的底色，露出来的是窗口黑——就是「从播放器下滑回
        // 主界面，顶部一大片黑」。iOS 17 更不能透明：透明会把它卡进无尽的布局
        // 循环（#213，iOS 17.5 模拟器可复现）。
        if #available(iOS 26.0, *) {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
                .presentationBackground(.clear)
        } else if #available(iOS 16.4, *) {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
                .presentationBackground(nowPlayingCoverBackdrop)
        } else {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
        }
    }

    /// 播放页盖层的不透明兜底底色，取主界面同色。
    ///
    /// 颜色显式按应用外观解析：播放页自己挂了 `.preferredColorScheme(.dark)`，
    /// 若交给系统在这个环境里动态解析，浅色主题下也会被解析成黑色。
    private var nowPlayingCoverBackdrop: Color {
        #if os(iOS)
        let style: UIUserInterfaceStyle
        switch settings.appearance.colorScheme {
        case .light: style = .light
        case .dark: style = .dark
        default: style = .unspecified
        }
        let traits = UITraitCollection(userInterfaceStyle: style)
        let base = activeTab == .library ? UIColor.systemGroupedBackground : UIColor.systemBackground
        return Color(uiColor: base.resolvedColor(with: traits))
        #else
        return Platform.windowBackgroundColor
        #endif
    }

    private var showsBottomNavigation: Bool {
        !settings.onlyLibrarySection && (lyricsOpen || !settings.otherSectionsAllOff)
    }

    private var usesIPadSidebar: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && showsBottomNavigation && !verticalTabBar && !dualBar
    }

    @ViewBuilder
    private var appContent: some View {
        if usesIPadSidebar {
            MainWindow(path: $iPadPath)
        } else {
            tabInterface
                .overlayPreferenceValue(CoverFlowSurfacePreference.self) { isCoverFlow in
                    if settings.showMainWindowAmbientBackground && !isCoverFlow {
                        MainWindowAmbientBackground(
                            colors: artworkStore.colors,
                            intensity: settings.mainWindowAmbientBackgroundIntensity
                        )
                        .ignoresSafeArea()
                    }
                }
        }
    }

    private func nowPlayingPresentation(usesSystemInteractiveDismissal: Bool) -> some View {
        // The cover animates its own way out; a SwiftUI animation would only
        // be layered on top of it.
        IOSNowPlayingPresentation(
            isPresented: $player.showNowPlaying,
            mode: settings.nowPlayingMode,
            usesSystemInteractiveDismissal: usesSystemInteractiveDismissal,
            dismissAnimation: nil
        ) {
            Group {
                if settings.appleMusicPlayerEnabled {
                    AppleMusicNowPlayingView(onOpenDestination: openDestination, backgroundColorScheme: resolvedColorScheme)
                } else {
                    NowPlayingView(onOpenDestination: openDestination, backgroundColorScheme: resolvedColorScheme)
                }
            }
            .environmentObject(player)
            .environmentObject(account)
            .environmentObject(settings)
        }
        .modifier(NowPlayingLoginPresenter())
        // The fullScreenCover sits above the root toast overlay, so re-host the
        // same ToastCenter on the page (#182).
        .overlay(alignment: .top) {
            if usesSystemInteractiveDismissal, let toast = toasts.current {
                ToastView(toast: toast)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: toasts.current)
        .environmentObject(toasts)
        .modifier(FavoriteDestinationPresenter(enabled: true))
    }

    @ViewBuilder
    private var tabInterface: some View {
        // 默认仍是 Antunes 的自定义胶囊。打开「Safari底栏」后整套换成
        // Kumone 原版的原生底栏 + 底部 accessory 播放控制器；旧的自定义
        // 底栏、头像折叠、歌词胶囊和自绘迷你播放条都不再构建。
        Group {
            if !dualBar, !verticalTabBar, safariTabBar, #available(iOS 26.0, *) {
                if customGlass {
                    customSafariInterface
                } else {
                    iOS26TabInterface
                }
            } else if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone {
                // 与 Safari 一样由原生 TabView 承载 zoom 转场。只保留一个宿主页，
                // 板块平移、壁纸与浮动底栏仍由 customTabInterface 管理。
                TabView {
                    Tab("主页", systemImage: "house") {
                        customTabInterface
                            .toolbarVisibility(.hidden, for: .tabBar)
                    }
                }
            } else {
                customTabInterface
            }
        }
        .coordinateSpace(name: "tabViewport")
        .onPreferenceChange(MiniPlayerFramePreference.self) { value in
            miniPlayerFrame = value
        }
    }

    /// Attach the bottom mini-player accessory only when something is playing.
    /// Leaving the modifier on with empty content still renders an empty,
    /// translucent accessory platter above the tab bar when idle (#35), so we
    /// apply it conditionally.
    @available(iOS 26.0, *)
    private var iOS26TabInterface: some View {
        iOS26TabView
            .environment(\.usesSafariBottomBar, true)
            .tabBarMinimizeBehavior(.onScrollDown)
            // Apply the accessory through a ViewModifier so the TabView keeps a
            // single identity across the hasCurrentTrack toggle. An if/else here
            // churns the TabView identity, which detaches the accessory's
            // matchedTransitionSource and makes the now-playing zoom anchor at
            // the screen centre (#57); not applying it when idle keeps the empty
            // accessory platter gone (#35).
            .modifier(MiniPlayerAccessoryModifier(
                isActive: (player.miniPlayerTrack != nil),
                transitionNamespace: nowPlayingTransition,
                colorScheme: resolvedColorScheme,
                inline: $safariInline
            ))
            .onDisappear { safariInline = nil }
            .animation(player.activeQishuiScene == nil ? AppAnimation.standard : nil, value: player.miniPlayerTrack != nil)
    }

    @available(iOS 26.0, *)
    private var iOS26TabView: some View {
        let items = visibleTabItems
        // 4.2 的独立圆钮由系统提供，位置跟随排序后的末项，播放条只放播放控件。
        let trailing = items.count > 1 ? items.last?.tab : nil
        return TabView(selection: $selectedTab) {
            ForEach(items) { item in
                Tab(value: item.tab, role: item.tab == trailing ? .search : nil) {
                    tabStack(item.tab) {
                        switch item.tab {
                        case .home: HomeView()
                        case .explore: ExploreView()
                        case .fm: FMView()
                        case .search: SearchView(query: "")
                        case .library: IOSLibraryView(showLogin: $showLogin)
                        }
                    }
                    .tint(Theme.accent)
                    .toolbarVisibility(customGlass ? .hidden : .automatic, for: .tabBar)
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        SafariTabIcon(item: item, selected: selectedTab == item.tab)
                    }
                }
            }
        }
        .tint(Theme.accent)
    }

    // The system accessory draws its own glass. Keep the same TabView and
    // navigation paths but supply both surfaces when custom glass is enabled.
    @available(iOS 26.0, *)
    private var customSafariInterface: some View {
        iOS26TabView
            .environment(\.usesSafariBottomBar, true)
            .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                let delta = value.translation
                guard abs(delta.height) > max(30, abs(delta.width)) else { return }
                customSafariCollapsed = delta.height < 0
            })
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !isReadingConversation {
                    customSafariDock
                        .frame(maxWidth: 640)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 6)
                        .frame(maxWidth: .infinity)
                }
            }
            .onDisappear { customSafariCollapsed = false }
    }

    @available(iOS 26.0, *)
    private var customSafariDock: some View {
        let items = visibleTabItems
        let inline = customSafariCollapsed && player.miniPlayerTrack != nil
        return VStack(spacing: 8) {
            if player.miniPlayerTrack != nil {
                HStack(spacing: 8) {
                    if inline, let current = items.first(where: { $0.tab == activeTab }) {
                        Button { customSafariCollapsed = false } label: {
                            SafariTabIcon(item: current, selected: true)
                                .frame(width: 48, height: 48)
                                .contentShape(Circle())
                        }
                        .accessibilityLabel("展开板块")
                        .background { AnyuGlassSurface(shape: Circle()) }
                    }
                    KumoneSafariMiniPlayer(presentation: inline ? .inlineAccessory : .bottomAccessory)
                        .frame(height: 48)
                        .background { AnyuGlassSurface(shape: Capsule()) }
                        .nowPlayingTransitionSource(in: nowPlayingTransition)
                    if inline, items.count > 1, let last = items.last {
                        Button {
                            selectedTab = last.tab
                            customSafariCollapsed = false
                        } label: {
                            Group {
                                if last.tab == .library, let url = safariAvatar {
                                    CachedAsyncImage(url: url, animated: false) {
                                        SafariTabIcon(item: last, selected: selectedTab == last.tab)
                                    }
                                    .frame(width: 34, height: 34)
                                    .clipShape(Circle())
                                } else {
                                    SafariTabIcon(item: last, selected: selectedTab == last.tab)
                                }
                            }
                                .frame(width: 48, height: 48)
                                .contentShape(Circle())
                        }
                        .accessibilityLabel(Text(last.title))
                        .background { AnyuGlassSurface(shape: Circle()) }
                    }
                }
                .font(.system(size: 21, weight: .semibold))
            }
            if !inline {
                GlassTabBar(items: items, selection: $selectedTab,
                            onReselect: { popToRoot($0) }, forceLabels: true)
                    .frame(height: 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceTabMotion ? nil : .spring(response: 0.32, dampingFraction: 0.88), value: inline)
    }

    private var safariAvatar: URL? {
        let raw = account.activePlatform == .qq ? qqAuth.avatarURL : account.profile?.avatarUrl ?? ""
        return raw.isEmpty ? nil : URL(string: raw)
    }

    private var customTabInterface: some View {
        customTabContent(size: interfaceSize)
            // 从页面读取可用宽度，避免横屏两个定宽胶囊撑大测量区域。
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: InterfaceSizeKey.self, value: geo.size)
                }
                .allowsHitTesting(false)
                .ignoresSafeArea(.keyboard)
            }
            .onPreferenceChange(InterfaceSizeKey.self) { size in
                guard size.width > 0, size.height > 0, size != interfaceSize else { return }
                interfaceSize = size
            }
    }

    /// 正在看某段私聊：这一页要独占整块屏幕，底栏和迷你播放条都不出现。
    private var isReadingConversation: Bool {
        binding(for: activeTab).wrappedValue.contains { destination in
            if case .conversation = destination { return true }
            return false
        }
    }

    /// 尺寸从偏好值里补进来；为 0 时按竖屏排版（此时不选横屏布局，避免闪一下再摆正）。
    private func customTabContent(size: CGSize) -> some View {
        Group {
            let isLandscape = size.width > size.height && size.width >= 500
                && (UIDevice.current.userInterfaceIdiom != .phone || windowVerticalSizeClass == .compact)
            let hasTrack = (player.miniPlayerTrack != nil)
            let showsBottomBar = showsBottomNavigation || (lyricsOpen && hasTrack)
            let playerOnly = hasTrack && !showsBottomBar
            let horizontal = isLandscape && hasTrack && showsBottomBar
            let equalWidth = horizontal && !lyricsOpen
            let sideInset: CGFloat = 18
            let gap: CGFloat = 10
            let layout = horizontal
                ? AnyLayout(HStackLayout(spacing: gap))
                : AnyLayout(VStackLayout(spacing: Theme.Layout.FloatingChrome.barSpacing))
            // 横屏关歌词时平分；开歌词则保留原来的 46:54。
            let playerWidth = equalWidth
                ? max(0, (size.width - sideInset * 2 - gap) / 2)
                : max(240, size.width * 0.46 - sideInset)
            let barHeight = Theme.Layout.FloatingChrome.tabBarHeight
            let bottomOffset: CGFloat = -14
            let landscapeBottomInset: CGFloat = 20
            let chromeHeight = verticalTabBar
                ? Theme.Layout.FloatingChrome.miniPlayerHeight
                : barHeight + (!horizontal && hasTrack && showsBottomBar
                    ? Theme.Layout.FloatingChrome.miniPlayerHeight + Theme.Layout.FloatingChrome.barSpacing : 0)
            let clearance = isReadingConversation
                ? 0 : dualBar ? CGFloat(isLandscape ? 148 : 132)
                : (verticalTabBar || hasTrack || showsBottomBar
                    ? chromeHeight + (isLandscape || verticalTabBar ? 0 : bottomOffset) + Theme.Layout.FloatingChrome.extraPadding
                    : Theme.Layout.scrollBreathingMargin)

            ZStack {
                // 最底层永远是当前板块的底色：即使某一帧所有页面都被 opacity 置 0
                // （见 `renderedTabs` 的注释），露出的也是页面同色而不是窗口白。
                Color.clear
                    .background(pageBackground(activeTab))
                if libraryGlassOn {
                    LibraryWallpaperBackground(
                        portrait: libraryWallpaper,
                        landscape: libraryWallpaperLandscape,
                        enabled: libraryWallpaperAllTabs || activeTab == .library || departingTab == .library,
                        engine: wallpaperPlayer,
                        active: true,
                        play: !showSettings && !player.showNowPlaying
                            && (libraryWallpaperAllTabs || activeTab == .library)
                            && binding(for: activeTab).wrappedValue.isEmpty
                    )
                }
                if settings.showHome {
                    page(.home, width: size.width) { tabStack(.home, sharedBackdrop: true) { HomeView() } }
                }
                if settings.showExplore {
                    page(.explore, width: size.width) { tabStack(.explore, sharedBackdrop: true) { ExploreView() } }
                }
                if settings.showFM {
                    page(.fm, width: size.width) { tabStack(.fm, sharedBackdrop: true) { FMView() } }
                }
                if settings.showSearch {
                    page(.search, width: size.width) { tabStack(.search, sharedBackdrop: true) { SearchView(query: "") } }
                }
                page(.library, width: size.width) { tabStack(.library, sharedBackdrop: true) { IOSLibraryView(showLogin: $showLogin) } }
            }
            // 顶栏靠这个判断要不要换成渐进模糊；这里只取几何方向，和底栏
            // 的 `horizontal`（还要求有正在播放的歌）解耦。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.isLandscapeWindow, isLandscape)
            .environment(\.floatingChromeClearance, clearance)
            .environment(\.miniPlayerFrame, miniPlayerFrame)
            .overlay(alignment: .bottom) {
                Group {
                if !isReadingConversation && (dualBar || verticalTabBar) {
                    VerticalBottomDock(items: visibleTabItems, selection: tabSelection,
                                       onReselect: { popToRoot($0) }, transitionNamespace: nowPlayingTransition,
                                       bottomPadding: landscapeBottomInset, size: size, dual: dualBar)
                        .ignoresSafeArea(.container, edges: .bottom)
                } else if !isReadingConversation {
                layout {
                    if hasTrack {
                        IOSMiniPlayerBar(presentation: .legacyOverlay,
                                         overlayHeight: horizontal || playerOnly ? barHeight : nil,
                                         morphNamespace: horizontal ? barGlass : nil)
                            .nowPlayingTransitionSource(in: nowPlayingTransition)
                            .frame(width: horizontal ? playerWidth : nil)
                            // 把播放条中线报给详情页，横屏封面据此决定高度。
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: MiniPlayerFramePreference.self,
                                        value: proxy.frame(in: .global)
                                    )
                                }
                            }
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if showsBottomBar {
                        GeometryReader { bottom in
                            // 底栏展开状态关在这一层：动画帧只重画底栏，不再带着
                            // 上面四个板块的页面一起重算（卡死根因）。
                            BottomBarSlot { expanded, morphing in
                                bottomBar(width: bottom.size.width,
                                          tabBarExpanded: expanded,
                                          morphing: morphing,
                                          // 横屏：两片玻璃要和迷你播放条待在同一个
                                          // 容器里才会互相吸；容器由外层统一提供。
                                          wrapsGlassContainer: !horizontal)
                            }
                        }
                        .frame(width: equalWidth ? playerWidth : nil, height: barHeight)
                    }
                }
                // 横屏时播放控制器就在底栏左边一格，让它和歌词/板块胶囊进同一个
                // 玻璃容器 —— 按住放大时它们会像原生底栏那样连出一道颈。
                .modifier(PlayerGlassMerger(enabled: horizontal))
                .padding(.horizontal, sideInset)
                // 横屏从屏幕底量 20pt，和竖屏的 34pt 安全区减去 14pt 一致。
                .padding(.bottom, isLandscape ? landscapeBottomInset : bottomOffset)
                }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .animation(size.width > 0 && player.activeQishuiScene == nil ? AppAnimation.standard : nil, value: player.miniPlayerTrack != nil)
                // 键盘可覆盖两条底栏，但不改变它们的位置或横竖布局。
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .ignoresSafeArea(.container, edges: isLandscape ? .bottom : [])
            }
            // 整屏底色：横屏左右两条安全区（刘海/圆角那两块）露的是窗口色，
            // 铺一层当前 tab 的底色并 ignore 安全区，才能和页面里一致。
            .background(pageBackground(activeTab).ignoresSafeArea())
        }
    }

    /// The bottom row, laid out the way Android's `.bar-row` does it. The two
    /// slots have complementary widths that add up to the row, so they animate
    /// against each other: one grows exactly as much as the other shrinks.
    /// Nothing is clipped and nothing is given a shadow here — the frames
    /// describe the layout, and each glass shape is drawn at its own width, so
    /// its rounded ends survive the morph.
    private func bottomBar(width: CGFloat,
                           tabBarExpanded tabsExpanded: Binding<Bool>,
                           morphing: Bool,
                           wrapsGlassContainer: Bool = true) -> some View {
        let setExpanded: (Bool) -> Void = { tabsExpanded.wrappedValue = $0 }
        let hasTrack = (player.miniPlayerTrack != nil)
        let showsNav = showsBottomNavigation
        let lyricSlot = lyricsOpen && hasTrack
        // Android: the avatar only ever replaces the strip in the lyric state
        // (`lyricsBar && t && !tabsExpanded`). With no lyric strip there is
        // nothing to fold into, so the strip is what shows — and, being the
        // only thing in the row, it sits centred.
        let expanded = showsNav && (tabsExpanded.wrappedValue || !lyricSlot)
        let folded = showsCollapsedLyric(tabBarExpanded: tabsExpanded.wrappedValue)

        // Android: `.tab-row{flex:0 0 auto}` keeps the pill at the width its
        // labels ask for; with the lyrics open it collapses to the avatar's
        // 64pt, and with four or more tabs the strip folds to its「词」circle.
        let navWidth: CGFloat = {
            guard showsNav else { return 0 }
            // 没有歌词条时整行铺满，和上面的播放条同宽：安卓 3~5 个板块也是
            // `.tabs{flex:1}` 均分，不是按内容宽度收缩。
            guard lyricSlot else { return width }
            if expanded {
                return folded ? max(0, width - 74) : min(intrinsicTabWidth, max(0, width - 74))
            }
            return 64
        }()

        let lyricWidth: CGFloat = {
            guard lyricSlot else { return 0 }
            guard showsNav else { return width }
            return max(0, width - navWidth - 10)
        }()

        // 展开后的目标宽度。标签胶囊按这个宽度排版，胶囊本身再跟着动画长出来，
        // 这样每一帧都不需要重排图标，也就不会出现从屏幕外滑进来的残影。
        let navTargetWidth: CGFloat = {
            guard showsNav else { return 0 }
            guard lyricSlot else { return width }
            return folded ? max(0, width - 74) : min(intrinsicTabWidth, max(0, width - 74))
        }()

        // A persistent glass shell avoids crossfading two material snapshots during collapse.
        let row = HStack(spacing: 10) {
            if lyricSlot {
                ZStack(alignment: .leading) {
                    // 单曲播放进度：按百分比从左到右填充歌词框背景。
                    // 折叠成「词」圆钮和展开成歌词胶囊共用这一层，
                    // 外层 Capsule 裁剪保证填充不出框；切歌换 id 直接重置，
                    // 不从上一首的进度回滑。
                    LyricProgressFill(clock: player.clock, duration: player.duration)
                        .id(player.miniPlayerTrack?.id)

                    LyricStripPill(morphing: morphing)
                        .opacity(folded ? 0 : 1)
                        .animation(nil, value: folded)
                        .allowsHitTesting(!folded && tabsExpanded.wrappedValue)
                        .accessibilityHidden(folded)

                    collapsedLyricButton(setExpanded: setExpanded)
                        .opacity(folded ? 1 : 0)
                        .animation(nil, value: folded)
                        .allowsHitTesting(folded)
                        .accessibilityHidden(!folded)
                }
                .frame(width: lyricWidth, height: 64, alignment: .leading)
                // 宽度动画期间只保留胶囊内的内容，别画到屏幕边上。
                .clipShape(Capsule(style: .continuous))
                // 整块玻璃都吃点击：否则点在歌词文字的留白上会穿到下面的歌单。
                .contentShape(Capsule(style: .continuous))
                .nativeGlassCapsule()
                .glassMorphID("lyric", in: barGlass)
                // 仅在板块展开时点歌词条才收起板块；歌词已展开时不触发状态变更。
                .onTapGesture {
                    if !folded && tabsExpanded.wrappedValue {
                        AppTouchFeedback.perform()
                        setExpanded(false)
                    }
                }
            }

            if showsNav {
                if #available(iOS 26.0, *) {
                    // iOS 26+：保持原有 navWidth × 64 槽位布局不变；
                    // 展开态由原生 UITabBar 自身渲染 Liquid Glass 胶囊与私有色散折射球，
                    // 收起态由独立头像圆球承载玻璃材质。
                    ZStack(alignment: .trailing) {
                        tabBar
                            .frame(width: navTargetWidth, height: 64, alignment: .trailing)
                            .scaleEffect(x: expanded ? 1 : 0.55, y: expanded ? 1 : 0.94, anchor: .trailing)
                            .opacity(expanded ? 1 : 0)
                            .allowsHitTesting(expanded)
                            .accessibilityHidden(!expanded)

                        if !expanded {
                            avatarButton(setExpanded: setExpanded)
                                .frame(width: 64, height: 64)
                                .clipShape(Circle())
                                .nativeGlassCircle()
                                .glassMorphID("nav", in: barGlass)
                                .transition(.opacity.combined(with: .scale(scale: 0.88)))
                        }
                    }
                    .frame(width: navWidth, height: 64, alignment: .trailing)
                } else {
                    ZStack(alignment: .trailing) {
                        tabBar
                            .frame(width: navTargetWidth, height: 64, alignment: .trailing)
                            .opacity(expanded ? 1 : 0)
                            .allowsHitTesting(expanded)
                            .accessibilityHidden(!expanded)

                        avatarButton(setExpanded: setExpanded)
                            .opacity(expanded ? 0 : 1)
                            .allowsHitTesting(!expanded)
                            .accessibilityHidden(expanded)
                    }
                    .frame(width: navWidth, height: 64, alignment: .trailing)
                    .clipShape(Capsule(style: .continuous))
                    .nativeGlassCapsule()
                    .glassMorphID("nav", in: barGlass)
                }
            }
        }
        // iOS 26：两颗胶囊放进同一个玻璃容器。系统会让靠得够近的两片玻璃
        // 连成一片 —— 按住放大时就是原生底栏那种「吸过去」的颈；旧系统照旧。
        return Group {
            if wrapsGlassContainer, #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 12) { row }
            } else {
                row
            }
        }
        // Without a lyric strip the row holds the tab pill alone; it stays
        // centred the way it was before the strip existed, as on Android.
        .frame(width: width, alignment: lyricSlot ? .leading : .center)
        // 两颗胶囊之间的空隙也归底栏，别让点击漏到底下的内容上。
        .background { Color.clear.contentShape(Rectangle()).onTapGesture {} }
        .animation(barAnimation, value: tabsExpanded.wrappedValue)
        .animation(barAnimation, value: lyricsOpen)
        .animation(barAnimation, value: hasTrack)
        .animation(barAnimation, value: folded)
    }

    /// With four or more tabs the strip has no room left: it folds into a
    /// round「词」button, and tapping it brings the strip back.
    private func collapsedLyricButton(setExpanded: @escaping (Bool) -> Void) -> some View {
        Button {
            setExpanded(false)
        } label: {
            Text("词")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 64, height: 64)
                .overlay {
                    Circle().strokeBorder(.white.opacity(resolvedColorScheme == .dark ? 0.08 : 0.22), lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开歌词")
    }

    /// Four or more tabs leave no width for the strip: it folds into a round
    /// 「词」button and the pair packs to the right, 10pt apart.
    private func showsCollapsedLyric(tabBarExpanded: Bool) -> Bool {
        lyricsOpen && (player.miniPlayerTrack != nil) && tabBarExpanded
            && showsBottomNavigation && visibleTabItems.count >= 4
    }

    private var tabSelection: Binding<IOSTab> {
        Binding(get: { selectedTab }, set: { next in
            guard next != selectedTab else { return }
            slideRevision += 1
            let revision = slideRevision
            departingTab = reduceTabMotion ? nil : activeTab
            selectedTab = next
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.39) {
                if slideRevision == revision { departingTab = nil }
            }
        })
    }

    private var tabBar: some View {
        GlassTabBar(items: visibleTabItems, selection: tabSelection) { tab in
            popToRoot(tab)
        }
        .frame(maxWidth: .infinity)
    }

    /// Bottom bar morph，与安卓端 360ms cubic-bezier(.32,.72,0,1) 一致。
    private var barAnimation: Animation {
        .timingCurve(0.32, 0.72, 0, 1, duration: 0.36)
    }

    /// 标签胶囊按文案要的宽度，和布局解耦后用来算展开态的分配。
    private var intrinsicTabWidth: CGFloat {
        min(UIScreen.main.bounds.width - 48,
            CGFloat(max(visibleTabItems.count, 1)) * (showsTabBarLabels ? 56 : 48)
              + (showsTabBarLabels ? 104 : 88))
    }

    /// The collapsed nav: the user's avatar in a glass circle. Tapping it brings
    /// the tab bar back; tapping the lyric strip on the left puts it away again.
    private func avatarButton(setExpanded: @escaping (Bool) -> Void) -> some View {
        Button {
            setExpanded(true)
        } label: {
            ZStack {
                Circle().fill(.clear)
                if let only = singleTabIcon {
                    (only == "dot.radiowaves.right" ? Image(uiImage: GlassTabBar.radioImage) : Image(systemName: only))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else if let raw = account.profile?.avatarUrl, let url = URL(string: raw) {
                    CachedAsyncImage(url: url, animated: false) {
                        Color.clear
                    }
                } else if QQMusicAuth.shared.isLoggedIn, let url = URL(string: QQMusicAuth.shared.avatarURL) {
                    CachedAsyncImage(url: url, animated: false) {
                        Color.clear
                    }
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(Circle())
            .frame(width: 64, height: 64)
            .overlay {
                Circle().strokeBorder(.white.opacity(resolvedColorScheme == .dark ? 0.08 : 0.22), lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开导航")
    }

    /// 只开一个板块且不是「我的」时，收起态直接显示该板块图标
    private var singleTabIcon: String? {
        guard visibleTabItems.count == 1, let only = visibleTabItems.first, only.tab != .library else { return nil }
        return only.icon
    }

    private func isTabEnabled(_ tab: IOSTab) -> Bool {
        switch tab {
        case .home: return settings.showHome
        case .explore: return settings.showExplore
        case .fm: return settings.showFM
        case .search: return settings.showSearch
        // 「我的」是兜底板块：其它四个全关时它才允许消失（此时下面 visibleTabItems 会兜底回它）。
        case .library: return settings.showLibrary || !settings.otherSectionsAllOff
        }
    }

    private var visibleTabItems: [GlassTabBar.Item] {
        let items = tabItems
        let enabled = items.filter { isTabEnabled($0.tab) }
        guard !enabled.isEmpty else { return items.filter { $0.tab == .library } }
        let order = tabOrder.split(separator: ",").map(String.init)
        func rank(_ tab: IOSTab) -> Int {
            let i = order.firstIndex(of: tab.rawValue)
            return i ?? order.count + 1
        }
        return enabled.sorted { rank($0.tab) < rank($1.tab) }
    }

    /// 当前实际要显示的板块。若 `selectedTab` 指向一个被设置关掉的板块
    /// （`settings.showHome` / `showExplore` / `showSearch` 为 false），
    /// 那个页面根本不在视图树里，`page()` 会把所有页面 opacity 置 0，
    /// 整屏就只剩窗口底色 —— 表现就是偶发全白屏。这里统一夹到第一个可见板块。
    /// 首帧只建当前板块；其余在第一次被选中时再建。
    private var followsCurrentOfficial: Bool {
        binding(for: activeTab).wrappedValue.prefersCurrentOfficial(onHome: activeTab == .home)
    }

    private var activeTab: IOSTab {
        if renderedTabs.contains(selectedTab) { return selectedTab }
        return renderedTabs.first ?? .library
    }

    /// 视图树里**真正构建出来**的板块，顺序与 `customTabInterface` 的 ZStack 一致。
    ///
    /// `page()` 靠 `activeTab == tab` 决定谁 opacity 1，所以 `activeTab` 只能在这
    /// 个集合里挑：一旦它指向一个没被构建的页面（例如设置里刚把该板块关掉、
    /// 而 `selectedTab` 还停在上面），五个页面会同时 opacity 0，整屏只剩窗口
    /// 底色 —— 这就是「偶发全白屏」。`page(.library)` 无条件构建，是最后的兜底。
    private var renderedTabs: [IOSTab] {
        var tabs: [IOSTab] = []
        if settings.showHome { tabs.append(.home) }
        if settings.showExplore { tabs.append(.explore) }
        if settings.showFM { tabs.append(.fm) }
        if settings.showSearch { tabs.append(.search) }
        tabs.append(.library)
        return tabs
    }

    private func ensureVisibleTab() {
        let visible = visibleTabItems
        if !visible.contains(where: { $0.tab == selectedTab }) {
            selectedTab = visible.first?.tab ?? .library
        }
    }

    /// 冷启动板块：auto 取第一个可用板块
    private func applyStartupTab() {
        ensureVisibleTab()
        let want = IOSTab(rawValue: startTab)
        if let want, visibleTabItems.contains(where: { $0.tab == want }) { selectedTab = want }
    }

    private func popToRoot(_ tab: IOSTab) {
        switch tab {
        case .home:
            guard !homePath.isEmpty else { return }
            homePath = []
        case .explore:
            guard !explorePath.isEmpty else { return }
            explorePath = []
        case .fm:
            guard !fmPath.isEmpty else { return }
            fmPath = []
        case .search:
            guard !searchPath.isEmpty else { return }
            searchPath = []
        case .library:
            guard !libraryPath.isEmpty else { return }
            libraryPath = []
        }
        AppTouchFeedback.perform()
    }

    /// 「我的」页工具条里的搜索按钮：切到搜索板块并回到它的根页。
    private func openSearch() {
        player.showNowPlaying = false
        if settings.showSearch {
            searchPath = []
            selectedTab = .search
        } else {
            // 搜索板块被关掉时 /search 路由不存在，改成在「我的」里推一层。
            libraryPath.appendIfNotCurrent(.search(""))
        }
    }

    /// 搜索页右上角的关闭按钮：有下钻就先退回搜索根页，否则回到上一个板块。
    private func closeSearch() {
        player.showNowPlaying = false
        if !searchPath.isEmpty {
            searchPath = []
            return
        }
        if case .search = libraryPath.last {
            libraryPath.removeLast()
            return
        }
        // 上一个板块可能已经关掉，甚至只剩「搜索」一个板块：这时落到
        // 仍然可见的板块，都没有就回「我的」（它始终存在）。
        let visible = visibleTabItems.map(\.tab).filter { $0 != .search }
        if visible.contains(previousTab) {
            selectedTab = previousTab
        } else if let fallback = visible.first {
            selectedTab = fallback
        } else {
            selectedTab = .library
        }
    }

    private func openDestination(_ destination: Destination) {
        player.showNowPlaying = false
        if usesIPadSidebar {
            iPadPath.appendIfNotCurrent(destination)
            return
        }

        let path = binding(for: activeTab)
        var destinations = path.wrappedValue
        destinations.appendIfNotCurrent(destination)
        path.wrappedValue = destinations
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        sharedBackdrop: Bool = false,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        NavigationStack(path: binding(for: tab)) {
            content()
                .appDestinations()
                .background {
                    let showsTabWallpaper = libraryGlassOn && (libraryWallpaperAllTabs || tab == .library)
                    if sharedBackdrop {
                        if showsTabWallpaper {
                            TransparentNavigationStackBacking(enabled: true)
                                .allowsHitTesting(false)
                        } else {
                            ZStack {
                                pageBackground(tab)
                                TransparentNavigationStackBacking(enabled: false)
                            }
                            .ignoresSafeArea()
                        }
                    } else {
                        // 在导航栈内把壁纸放在不透明底色上，否则底色会盖住壁纸。
                        ZStack {
                            pageBackground(tab)
                            if showsTabWallpaper {
                                // NavigationStack has an opaque backing. Counter the page translation
                                // inside its clipped viewport, keeping the wallpaper in window coordinates.
                                GeometryReader { geo in
                                    LibraryWallpaperBackground(
                                        portrait: libraryWallpaper, landscape: libraryWallpaperLandscape,
                                        enabled: true, engine: wallpaperPlayer, active: activeTab == tab,
                                        play: !showSettings && !player.showNowPlaying && binding(for: tab).wrappedValue.isEmpty
                                    )
                                    .offset(x: -geo.frame(in: .named("tabViewport")).minX)
                                    .transaction { $0.animation = nil }
                                }
                                .clipped()
                                .allowsHitTesting(false)
                            }
                        }
                        .ignoresSafeArea()
                    }
                }
                .progressiveTopBarInLandscape()
        }
        .publishesWindowHorizontalInsets()
    }

    /// 横屏的左右安全区由 SwiftUI 的页面底色铺满，不改写场景窗口。
    /// 「我的」是 grouped List（灰），其余页是普通 ScrollView（白）。
    private func pageBackground(_ tab: IOSTab) -> Color {
        #if os(iOS)
        tab == .library ? Color(uiColor: .systemGroupedBackground) : Platform.windowBackgroundColor
        #else
        Platform.windowBackgroundColor
        #endif
    }

    private func page<Content: View>(
        _ tab: IOSTab, width: CGFloat,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let order = visibleTabItems.map(\.tab)
        let side: CGFloat = (order.firstIndex(of: tab) ?? order.count) < (order.firstIndex(of: activeTab) ?? 0) ? -1 : 1
        return content()
            .environment(\.pageBaseColor, pageBackground(tab))
            .offset(x: activeTab == tab ? 0 : side * width)
            .animation(reduceTabMotion ? nil : .timingCurve(0.32, 0.72, 0, 1, duration: 0.38), value: activeTab)
            .opacity(activeTab == tab || departingTab == tab ? 1 : 0)
            .allowsHitTesting(activeTab == tab)
            .accessibilityHidden(activeTab != tab)
            .transformPreference(CoverFlowSurfacePreference.self) {
                if activeTab != tab { $0 = false }
            }
            .zIndex(activeTab == tab ? 1 : 0)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        switch tab {
        case .home: return $homePath
        case .explore: return $explorePath
        case .fm: return $fmPath
        case .search: return $searchPath
        case .library: return $libraryPath
        }
    }
}

private struct FavoriteDestinationPresenter: ViewModifier {
    let enabled: Bool
    @ObservedObject private var likePicker = CrossPlatformLikePickerState.shared

    func body(content: Content) -> some View {
        content
            .confirmationDialog("选择收藏账号", isPresented: Binding(
                get: { enabled && likePicker.favoriteTrack != nil },
                set: { if enabled && !$0 { likePicker.favoriteTrack = nil } }
            ), titleVisibility: .visible, presenting: likePicker.favoriteTrack) { track in
                FavoriteAccountMenuItems(track: track)
                Button("取消", role: .cancel) {}
            }
        .sheet(item: Binding(get: { enabled ? likePicker.pendingRequest : nil }, set: { if enabled { likePicker.pendingRequest = $0 } })) { req in
            CrossPlatformCandidatePickerView(
                originalTitle: req.original.name,
                targetPlatform: req.targetPlatform,
                candidates: req.candidates,
                isRemoval: req.isRemoval,
                onSelect: { chosen in
                    likePicker.pendingRequest = nil
                    Task { await req.onSelect(chosen) }
                },
                onCancel: {
                    likePicker.pendingRequest = nil
                }
            )
        }
    }
}

enum IOSTab: String, Hashable {
    case home, explore, fm, search, library
}

extension IOSPlaybackWindow {
    private var tabItems: [GlassTabBar.Item] {
        let bold = bottomBarIconWeight == "bold"
        return [
            .init(tab: .home, title: "推荐", icon: bold ? "house.fill" : "house"),
            .init(tab: .explore, title: account.activePlatform.isExtraPlatform ? "探索" : "精选", icon: bold ? "square.grid.2x2.fill" : "square.grid.2x2"),
            .init(tab: .fm, title: "漫游", icon: bold ? "dot.radiowaves.right" : "dot.radiowaves.left.and.right"),
            .init(tab: .search, title: "搜索", icon: "magnifyingglass"),
            .init(tab: .library, title: "我的", icon: bold ? "person.crop.circle.fill" : "person"),
        ]
    }
}

/// 底栏展开/收起状态的家。
///
/// 它原来是 `IOSMainWindow` 的 `@State`，而四个板块的页面
/// （`page(.home)/.explore/.search/.library`）与底栏在同一个 body 里。
/// 于是底栏每动画一帧，四个页面 body 全部跟着重算一遍；连续点开合就把
/// 主线程排满，表现为整个 App 卡死。把状态下放到这一层之后，动画帧只会
/// 重画底栏本身。
/// 横屏把迷你播放条和底栏放进同一个 `GlassEffectContainer`；竖屏保持原样。
private struct PlayerGlassMerger: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled, #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 12) { content }
        } else {
            content
        }
    }
}

private struct BottomBarSlot<Content: View>: View {
    @State private var expanded = false
    /// 一次 morph 的时长。玻璃要按新宽度重采样、歌词要重排，
    /// 两条动画叠在同一层上时单帧工作量是单条的几倍。
    private let morphDuration: Double = 0.36

    /// 「最后一步说话」：新动作立刻打断上一次——取消它的收尾任务、
    /// 把目标改成新值（SwiftUI 让同一条属性动画重定向，不会叠出新轨），
    /// 收尾任务结束就自己清空，之后不再有任何残留工作。
    @State private var morphTask: Task<Void, Never>?
    /// 机械抖动保护：同一瞬间的重复触摸直接丢弃。
    @State private var lastRequestAt = Date.distantPast
    /// 正在形变的这 0.36 秒。底栏里的逐字擦亮要知道，
    /// 免得和「玻璃按新宽度重采样」抢同一帧。
    @State private var isMorphing = false

    let content: (Binding<Bool>, Bool) -> Content

    var body: some View {
        content(Binding(get: { expanded },
                        set: { next in request(next) }),
                isMorphing)
    }

    private func request(_ next: Bool) {
        guard next != expanded else { return }
        let now = Date()
        guard now.timeIntervalSince(lastRequestAt) > 0.02 else { return }
        lastRequestAt = now

        // 打断上一次：它挂的收尾任务立刻作废，本次动作独立成立。
        morphTask?.cancel()

        // 形变期间把底栏里的逐字擦亮停掉（见 LyricStripPill.morphing）。
        isMorphing = true
        withAnimation(.timingCurve(0.32, 0.72, 0, 1, duration: morphDuration)) {
            expanded = next
        }

        morphTask = Task { @MainActor in
            let ns = UInt64((morphDuration + 0.02) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { return }
            // 本次动作彻底结束：清掉收尾任务、放开擦亮，后续不再有任何残留工作。
            isMorphing = false
            morphTask = nil
        }
    }
}

private enum NowPlayingTransitionID {
    static let surface = "now-playing-surface"
}

/// Login requested from the player must be presented by the player itself:
/// the main window is already presenting its full-screen cover on iOS 18+.
/// Keeping this state here also makes cancellation return to the same player.
private struct NowPlayingLoginPresenter: ViewModifier {
    @EnvironmentObject private var account: AccountStore
    @State private var showLogin = false

    func body(content: Content) -> some View {
        content
            .environment(\.openLogin, { showLogin = true })
            .sheet(isPresented: $showLogin) {
                LoginSheet()
                    .environmentObject(account)
            }
    }
}

// MARK: - 竖式底栏

private struct VerticalBottomDock: View {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    let onReselect: (IOSTab) -> Void
    let transitionNamespace: Namespace.ID
    let bottomPadding: CGFloat
    /// Measured by `InterfaceSizeKey` outside the dock. Keeping the dock free
    /// of its own full-screen `GeometryReader` is important: the mini player is
    /// also the iOS 18 zoom-transition source, and a source hosted inside that
    /// reader makes the system scale the reader's whole-screen host (the home
    /// page) while the player is presented.
    let size: CGSize
    let dual: Bool
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var accounts = false
    private let diameter = Theme.Layout.FloatingChrome.miniPlayerHeight

    var body: some View {
            let inset: CGFloat = size.width < 360 ? 10 : 18
            let playerWidth = max(0, size.width - inset * 2 - diameter - 8)
            // 圆钮与板块、账号菜单共用一个锚点。双排只把锚点移至主播放器行。
            let triggerBottom = bottomPadding + (dual ? DualPlayerDock.firstRowCenter - diameter / 2 : 0)
            let railBottom = triggerBottom + diameter + 8
            ZStack(alignment: .bottomTrailing) {
                if expanded || accounts {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            expanded = false
                            accounts = false
                        }
                        .accessibilityHidden(true)
                }

                if dual {
                    DualPlayerDock()
                        .nowPlayingTransitionSource(in: transitionNamespace)
                        .padding(.horizontal, inset)
                        .padding(.bottom, bottomPadding)
                } else if player.miniPlayerTrack != nil {
                    IOSMiniPlayerBar(presentation: .legacyOverlay, overlayHeight: diameter,
                                     verticalWidth: playerWidth)
                        .nowPlayingTransitionSource(in: transitionNamespace)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(key: MiniPlayerFramePreference.self,
                                                       value: proxy.frame(in: .global))
                            }
                        }
                        .padding(.leading, inset)
                        .padding(.trailing, inset + diameter + 8)
                        .padding(.bottom, bottomPadding)
                }

                trigger
                    .padding(.trailing, inset)
                    .padding(.bottom, triggerBottom)

                if expanded {
                    VerticalGlassRail(items: items, selection: $selection, onReselect: onReselect,
                                      available: size.height - railBottom - 12)
                        .accessibilityAction(.escape) { expanded = false }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.15, anchor: .bottom).combined(with: .opacity))
                        .padding(.trailing, inset - (Theme.Layout.FloatingChrome.tabBarHeight - diameter) / 2)
                        .padding(.bottom, railBottom)
                }

                if accounts {
                    QuickAccountList(showQuickAccountPopover: $accounts, hugsContent: true)
                        .compatGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .padding(.trailing, inset)
                        .padding(.bottom, railBottom)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity))
                        .zIndex(1)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
            .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86), value: expanded)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: accounts)
    }

    @ViewBuilder
    private func selectedIcon(_ item: GlassTabBar.Item) -> some View {
        Group {
            if #available(iOS 26.0, *) {
                SafariTabIcon(item: item, selected: true)
            } else if item.icon == "dot.radiowaves.right" {
                Image(uiImage: GlassTabBar.radioImage)
            } else {
                Image(systemName: item.icon).symbolVariant(.fill)
            }
        }
        .font(.system(size: 23, weight: .semibold))
        .foregroundStyle(Theme.accent)
    }

    private func openAccounts() {
        AppTouchFeedback.perform()
        expanded = false
        accounts.toggle()
    }

    private func toggleSections() {
        AppTouchFeedback.perform()
        if accounts { accounts = false } else { expanded.toggle() }
    }

    private var triggerFace: some View {
        ZStack {
            if let current = items.first(where: { $0.tab == selection }) ?? items.first {
                selectedIcon(current)
            }
        }
        .frame(width: diameter, height: diameter)
        .nativeGlassCircle()
        .contentShape(Circle())
    }

    private var trigger: some View {
        Group {
            if #available(iOS 17.0, *) {
                triggerFace
                    .gesture(LongPressGesture(minimumDuration: 0.4).exclusively(before: TapGesture())
                        .onEnded { gesture in
                            switch gesture {
                            case .first: openAccounts()
                            case .second: toggleSections()
                            }
                        })
            } else {
                // iOS 16 不让点按等待 SwiftUI 的互斥长按手势判定。
                // 触控层在玻璃之上，系统材质和自建玻璃共用整个圆形热区。
                ZStack {
                    triggerFace.allowsHitTesting(false)
                    DockTriggerControl(onTap: toggleSections, onHold: openAccounts)
                        .frame(width: diameter, height: diameter)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(accounts ? "关闭账号列表" : (expanded ? "收起板块" : "展开板块"))
        .accessibilityHint("长按切换账号")
        .accessibilityAction { toggleSections() }
        .accessibilityAction(named: Text("切换账号")) {
            expanded = false
            accounts = true
        }
    }
}

private struct DockTriggerControl: UIViewRepresentable {
    let onTap: () -> Void
    let onHold: () -> Void

    final class Control: UIControl {
        var onTap: (() -> Void)?
        var onHold: (() -> Void)?

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            UIBezierPath(ovalIn: bounds).contains(point)
        }

        @objc func tap() { onTap?() }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            onHold?()
        }
    }

    func makeUIView(context: Context) -> Control {
        let control = Control(frame: .zero)
        control.addTarget(control, action: #selector(Control.tap), for: .touchUpInside)
        let hold = UILongPressGestureRecognizer(target: control, action: #selector(Control.hold(_:)))
        hold.minimumPressDuration = 0.4
        // 长按一旦生效，取消本次 UIControl 跟踪，松手时不会再触发点按。
        hold.cancelsTouchesInView = true
        control.addGestureRecognizer(hold)
        return control
    }

    func updateUIView(_ control: Control, context: Context) {
        control.onTap = onTap
        control.onHold = onHold
    }
}

// MARK: - Mini player bar for iOS

@available(iOS 26.0, *)
struct SafariTabIcon: View {
    let item: GlassTabBar.Item
    let selected: Bool
    @AppStorage("bottomBarIconWeight") private var weight = "thin"

    var body: some View {
        if weight != "bold" {
            GlassTabBar.safariThinIcon(item.icon, selected: selected)
        } else if item.tab == .fm {
            Image(uiImage: GlassTabBar.radioImage)
        } else {
            Image(systemName: item.icon)
        }
    }
}

@available(iOS 26.0, *)
private struct MiniPlayerAccessoryModifier: ViewModifier {
    let isActive: Bool
    let transitionNamespace: Namespace.ID
    let colorScheme: ColorScheme
    @Binding var inline: Bool?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            // The first station must not replace the entire TabView as the accessory appears.
            content.tabViewBottomAccessory(isEnabled: isActive) { accessory }
        } else if isActive {
            content.tabViewBottomAccessory { accessory }
        } else {
            content
        }
    }

    private var accessory: some View {
        IOSMiniPlayerAccessory(transitionNamespace: transitionNamespace, inline: $inline)
            .environment(\.colorScheme, colorScheme)
    }
}

@available(iOS 26.0, *)
private struct IOSMiniPlayerAccessory: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let transitionNamespace: Namespace.ID
    @Binding var inline: Bool?

    var body: some View {
        KumoneSafariMiniPlayer(presentation: presentation)
            // Match the complete system accessory, never only its artwork.
            .nowPlayingTransitionSource(in: transitionNamespace)
            .onChange(of: placementIsInline, initial: true) { _, isInline in
                if let isInline, inline != isInline { inline = isInline }
            }
    }

    private var placementIsInline: Bool? {
        placement.map { $0 == .inline }
    }

    private var presentation: IOSMiniPlayerBar.Presentation {
        NowPlayingPresentationMetrics.shouldUseInlineMiniPlayerLayout(
            placementIsInline: placementIsInline,
            lastKnownPlacementIsInline: inline
        ) ? .inlineAccessory : .bottomAccessory
    }
}

/// Kumone 原版 iOS 底部 accessory 播放控制器的 SwiftUI 移植。
///
/// 对应备用源码 `Features/Player/IOSMiniPlayerView+iOS.swift`：
/// - 尺寸、圆角、字号、图标字重、间距和按钮命中区域都与原版一致；
/// - 普通状态是「封面与歌曲信息 + 上一首 + 播放/暂停 + 下一首」；
/// - 系统把 accessory 收进底栏时只保留封面、歌曲信息和播放/暂停；
/// - 漫游中上一首置灰而不是替换成删除按钮，也不再保留 Antunes 自绘播放条
///   的播放列表按钮。玻璃表面完全由系统 accessory 提供，避免嵌套材质。
@available(iOS 26.0, *)
private struct KumoneSafariMiniPlayer: View {
    let presentation: IOSMiniPlayerBar.Presentation
    @EnvironmentObject private var player: PlayerService

    private var isInline: Bool { presentation == .inlineAccessory }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                player.showNowPlaying = true
            } label: {
                summary
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("打开正在播放")
            .accessibilityIdentifier("mini-player-now-playing")

            if !isInline {
                transportButton(
                    symbol: "backward.fill",
                    size: 14,
                    weight: .semibold,
                    tint: .secondary,
                    label: "上一首",
                    action: player.previous
                )
                .disabled(player.isFMMode)
                .opacity(player.isFMMode ? 0.35 : 1)
            }

            transportButton(
                symbol: player.isPlaying ? "pause.fill" : "play.fill",
                size: 15,
                weight: .bold,
                tint: .primary,
                label: player.isPlaying ? "暂停" : "播放",
                action: player.togglePlayPause
            )

            if !isInline {
                transportButton(
                    symbol: "forward.fill",
                    size: 14,
                    weight: .semibold,
                    tint: .secondary,
                    label: "下一首",
                    action: player.next
                )
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(expandGesture)
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: 8) {
            CachedAsyncImage(url: player.miniPlayerTrack?.album.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: metadataSpacing) {
                Text(player.miniPlayerTrack?.name ?? "")
                    .font(.system(size: isInline ? 10 : 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(player.miniPlayerTrack?.artistNames ?? "")
                    .font(.system(size: isInline ? 8 : 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(player.miniPlayerTrack == nil ? 0 : 1)
    }

    private var artworkSize: CGFloat { isInline ? 28 : 32 }
    private var metadataSpacing: CGFloat { isInline ? 2 : 3 }

    private func transportButton(
        symbol: String,
        size: CGFloat,
        weight: Font.Weight,
        tint: HierarchicalShapeStyle,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
    }

    private var accessibilityLabel: String {
        let title = player.miniPlayerTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.miniPlayerTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var expandGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onEnded { value in
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                AppTouchFeedback.perform()
                player.showNowPlaying = true
            }
    }
}

private extension View {
    @ViewBuilder
    func nowPlayingTransitionSource(in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, *) {
            matchedTransitionSource(
                id: NowPlayingTransitionID.surface,
                in: namespace
            )
        } else {
            // Pre-18 slides the full-screen cover up; there is no zoom to
            // pair with.
            self
        }
    }
}

/// Renders mini-player content inside either a system-owned tab accessory or
/// the material-backed compatibility overlay used before iOS 26.
///
/// Do not add a background for `bottomAccessory` or `inlineAccessory`: the
/// tab view owns their Liquid Glass surface and adding another material creates
/// a visibly nested card.
struct IOSMiniPlayerBar: View {
    enum Presentation {
        case bottomAccessory
        case inlineAccessory
        case legacyOverlay

        var isInline: Bool { self == .inlineAccessory }
        var drawsBackground: Bool { self == .legacyOverlay }
    }

    @EnvironmentObject private var player: PlayerService
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openDestination) private var openDestination
    let presentation: Presentation
    var overlayHeight: CGFloat? = nil
    var verticalWidth: CGFloat? = nil
    var onToggleLyrics: (() -> Void)?
    /// 横屏时和歌词、板块胶囊共用同一个玻璃容器，会让靠得够近的两片玻璃吸在一起。
    var morphNamespace: Namespace.ID? = nil

    /// 长按发生的时刻。系统 `Button` 和 `TapGesture` 都在**抬手**时触发，
    /// 所以长按之后松手同样会「进入播放页」；记下长按时刻，把紧跟着的那次
    /// 抬手当成无效动作丢掉——长按只算按住，不产生跳转。
    @State private var longPressAt: Date?
    @State private var showPlaybackQueue = false

    var body: some View {
        playerBarSurface
            .background {
                // 胶囊里封面和控制按钮之外的留白，也算「轻点一次进入」，
                // 免得点了条子却没反应。
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { openNowPlayingIfShortTap() }
            }
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.4)
                    .onEnded { _ in longPressAt = Date() }
            )
            .simultaneousGesture(expandGesture)
            .sheet(isPresented: $showPlaybackQueue) {
                IOSPlaybackQueueView()
                    .modifier(OfflinePlaybackAlert(player: player, onDownloads: {
                        showPlaybackQueue = false
                        openDestination(.downloaded)
                    }))
                    .modifier(MeteredDownloadAlert())
            }
    }

    /// 轻点一次进入播放页；长按之后的那次抬手不算。
    private func openNowPlayingIfShortTap() {
        if let t = longPressAt, Date().timeIntervalSince(t) < 0.6 { return }
        longPressAt = nil
        showNowPlaying()
    }

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation.drawsBackground {
            // Same surface as the tab bar pill so the two read as one glass family.
            //
            // No `.shadow` here: Liquid Glass is composited by the system in its
            // own layer, and a SwiftUI shadow is rebuilt from that layer's alpha.
            // When the now-playing zoom cover dismisses, the glass re-samples its
            // backdrop every frame, so the shadow drops and pops back — the black
            // halo the player bar had was flickering, not shading. The tab pill
            // never had one; the blur and the hairline are the separation.
            content
                .frame(height: overlayHeight)
                .nativeGlassCapsule()
                .glassMorphID("player", in: morphNamespace)
                .overlay {
                    Capsule()
                        .strokeBorder(.white.opacity(colorScheme == .dark ? 0.08 : 0.22),
                                      lineWidth: 0.5)
                }
        } else {
            content
        }
    }

    private var transportWidth: CGFloat {
        guard let verticalWidth else { return 44 }
        return min(44, max(32, (verticalWidth - 112) / 4))
    }

    private var content: some View {
        HStack(spacing: verticalWidth == nil ? 4 : 0) {
            summarySlot
                .accessibilityIdentifier("mini-player-now-playing")


            if !presentation.isInline {
                // 漫游里"上一首"没有意义：这一格换成删除，把当前这首从漫游里剔掉。
                Button(action: player.isFMMode ? player.fmTrash : player.previous) {
                    Image(systemName: player.isFMMode ? "trash" : "backward.fill")
                        .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                        .foregroundStyle(.primary)
                        .frame(width: transportWidth, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel(player.isFMMode ? "不喜欢，换一首" : "上一首")
            }

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                    .foregroundStyle(.primary)
                    .frame(width: transportWidth, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            if !presentation.isInline {
                Button(action: player.next) {
                    Image(systemName: "forward.fill")
                        .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                        .foregroundStyle(.primary)
                        .frame(width: transportWidth, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("下一首")

                Button {
                    showPlaybackQueue = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 18, weight: .heavy))
                        .foregroundStyle(.primary)
                        .frame(width: transportWidth, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("播放列表")
                .accessibilityIdentifier("mini-player-queue")
            }
        }
        .padding(.leading, verticalWidth == nil ? 12 : 8)
        .padding(.trailing, verticalWidth == nil ? 6 : 4)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
    }

    private var summarySlot: some View {
        Button(action: openNowPlayingIfShortTap) {
            trackSummary(for: player.miniPlayerTrack)
        }
        .buttonStyle(.plain)
        .frame(height: artworkSize)
        .accessibilityLabel(nowPlayingAccessibilityLabel)
        .accessibilityHint("打开正在播放")
    }

    private func trackSummary(for track: Track?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            CachedAsyncImage(url: track?.album.picUrl?.resizedImageURL(128))
                .frame(
                    width: artworkSize,
                    height: artworkSize
                )
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)

            VStack(alignment: .leading, spacing: metadataSpacing) {
                Text(track?.name ?? "")
                    .font(titleFont)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(track?.artistNames ?? "")
                    .font(artistFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(track == nil ? 0 : 1)
    }

    private var artworkSize: CGFloat {
        presentation.isInline ? 28 : 32
    }

    private var titleFont: Font {
        .system(size: presentation.isInline ? 10 : 13, weight: .semibold)
    }

    private var artistFont: Font {
        .system(size: presentation.isInline ? 8 : 10)
    }

    private var metadataSpacing: CGFloat {
        presentation.isInline ? 2 : 3
    }

    private var nowPlayingAccessibilityLabel: String {
        let title = player.miniPlayerTrack?.name ?? String(localized: "正在播放")
        guard let artist = player.miniPlayerTrack?.artistNames, !artist.isEmpty else {
            return title
        }
        return "\(title)，\(artist)"
    }

    private var expandGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onEnded { value in
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        AppTouchFeedback.perform()
        player.showNowPlaying = true
    }
}

// MARK: - iOS Library View

private struct QuickAccountList: View {
    @Binding var showQuickAccountPopover: Bool
    var hugsContent: Bool = false
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared

    private struct QuickAccountItem: Identifiable {
        let id: String
        let nickname: String
        let platformLabel: String
        let avatarURL: URL?
        let isActive: Bool
        /// 这份保存的登录已经被平台判成过期，需要在名字后面提示重新登录。
        var isExpired: Bool = false
        let onSelect: () -> Void
    }

    private var quickAccountItems: [QuickAccountItem] {
        var items: [QuickAccountItem] = []
        for saved in account.savedAccounts {
            let isActive = account.hasAuthCookie && account.authenticatedAccountID == saved.id
            items.append(QuickAccountItem(
                id: "ne:\(saved.id)",
                nickname: saved.nickname.isEmpty ? "网易云账号" : saved.nickname,
                platformLabel: "网易云",
                avatarURL: saved.avatarUrl?.resizedImageURL(80),
                isActive: isActive,
                isExpired: AccountSessionHealth.isExpired(platform: .netease, id: String(saved.id)),
                onSelect: {
                    showQuickAccountPopover = false
                    guard !isActive else { return }
                    Task {
                        do {
                            try await account.switchSavedAccount(saved.id)
                        } catch {
                            ToastCenter.shared.show("切换失败：\(error.localizedDescription)")
                        }
                    }
                }
            ))
        }
        for saved in qqAuth.savedAccounts {
            let isActive = !account.hasAuthCookie && qqAuth.isLoggedIn && qqAuth.uin == saved.id
            items.append(QuickAccountItem(
                id: "qq:\(saved.id)",
                nickname: saved.nickname.isEmpty ? "QQ音乐用户" : saved.nickname,
                platformLabel: "QQ 音乐",
                avatarURL: URL(string: saved.avatarURL),
                isActive: isActive,
                isExpired: AccountSessionHealth.isExpired(platform: .qq, id: saved.id),
                onSelect: {
                    showQuickAccountPopover = false
                    guard !isActive else { return }
                    Task {
                        do {
                            try await qqAuth.switchAccount(saved.id)
                            await qqAuth.refreshLibrary()
                            ToastCenter.shared.show("已切换至 QQ 音乐")
                        } catch {
                            ToastCenter.shared.show("切换失败：\(error.localizedDescription)")
                        }
                    }
                }
            ))
        }
        for saved in extraAuth.savedAccounts {
            let isActive = !account.hasAuthCookie && !qqAuth.isLoggedIn && extraAuth.isLoggedIn && extraAuth.activeAccountID == saved.id
            items.append(QuickAccountItem(
                id: "ex:\(saved.id)",
                nickname: saved.nickname.isEmpty ? "\(saved.platform.displayName)用户" : saved.nickname,
                platformLabel: saved.platform.displayName,
                avatarURL: URL(string: saved.avatarURL),
                isActive: isActive,
                isExpired: AccountSessionHealth.isExpired(platform: saved.platform, id: saved.userID),
                onSelect: {
                    showQuickAccountPopover = false
                    guard !isActive else { return }
                    Task {
                        do {
                            try await extraAuth.switchAccount(saved.id)
                            ToastCenter.shared.show("已切换至 \(saved.platform.displayName)")
                        } catch {
                            ToastCenter.shared.show("切换失败：\(error.localizedDescription)")
                        }
                    }
                }
            ))
        }
        return items.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return false
        }
    }

    @ViewBuilder
    var body: some View {
        let items = quickAccountItems
        let rows = VStack(spacing: 2) {
            if items.isEmpty {
                Text("暂无已登录账号")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                ForEach(items) { item in
                    Button(action: item.onSelect) {
                        HStack(spacing: 10) {
                            if let avatarURL = item.avatarURL {
                                CachedAsyncImage(url: avatarURL, animated: false)
                                    .frame(width: 30, height: 30)
                                    .clipShape(Circle())
                            } else {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 30, height: 30)
                                    .foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.nickname)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if item.isExpired {
                                    Text("（登录过期，请重新登录）")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                }
                                Text(item.platformLabel)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if item.isActive {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(6)
        let content = ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
        .frame(width: 244)
        .frame(maxHeight: 340)
        .fixedSize(horizontal: true, vertical: hugsContent)

        if #available(iOS 16.4, *) {
            content.presentationCompactAdaptation(.popover)
        } else {
            content
        }
    }
}

struct IOSLibraryView: View {
    @AppStorage("customGlass") private var customGlass = false
    @AppStorage("showQuickAccount") private var showQuickAccount = true
    @AppStorage("showQuickSearch") private var showQuickSearch = true
    @AppStorage("showQuickMessages") private var showQuickMessages = true

    @AppStorage("libraryGlass") private var libraryGlassOn = false
    @Binding var showLogin: Bool
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @ObservedObject private var allLikedModel = AllPlatformLikedModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasUnreadMessages = false
    @State private var showQuickAccountPopover = false
    @AppStorage("libraryOrder") private var libraryOrder = "liked,localPlaylists,daily,recents,collections,downloads,cloud,rank"
    @AppStorage("libraryShowsLiked") private var libraryShowsLiked = true
    @AppStorage("libraryShowsLocalPlaylists") private var libraryShowsLocalPlaylists = true
    @AppStorage("libraryShowsDaily") private var libraryShowsDaily = true
    @AppStorage("libraryShowsRecents") private var libraryShowsRecents = true
    @AppStorage("libraryShowsRank") private var libraryShowsRank = true
    @AppStorage("libraryShowsCollections") private var libraryShowsCollections = true
    @AppStorage("libraryShowsDownloads") private var libraryShowsDownloads = true
    @AppStorage("libraryShowsCloud") private var libraryShowsCloud = true
    @AppStorage("libraryShowsCreatedPlaylists") private var libraryShowsCreatedPlaylists = true
    @AppStorage("allLikedInCreated") private var allLikedInCreated = false
    @AppStorage("libraryShowsCollectedPlaylists") private var libraryShowsCollectedPlaylists = true
    @AppStorage("libraryShowsOtherAccountsPlaylists") private var libraryShowsOtherAccountsPlaylists = false
    @AppStorage("libraryHiddenOtherAccountScopes") private var libraryHiddenOtherAccountScopes = ""
    @StateObject private var otherAccountPlaylists = OtherAccountPlaylistsModel()

    /// 其他账号歌单的缓存签名：只在这些值变化时才重新拉取。
    private var otherAccountsTaskKey: String {
        guard libraryShowsOtherAccountsPlaylists else { return "off" }
        let ids = PlaybackSources.shared.savedAccounts()
            .map { $0.key }
            .filter { $0 != activeAccountKey }
            .sorted()
        return "on|\(account.activePlatform.rawValue)|\(activeAccountKey ?? "-")|\(libraryHiddenOtherAccountScopes)|\(ids.joined(separator: ","))"
    }

    /// 当前正在使用的账号键（只排除它本人；同平台的其他账号仍然会列出来）。
    private var activeAccountKey: String? {
        let platform = account.activePlatform
        let accountID: String?
        switch platform {
        case .netease: accountID = account.authenticatedAccountID.map(String.init)
        case .qq: accountID = qqAuth.isLoggedIn ? qqAuth.uin : nil
        case .kugou, .qishui, .bodian: accountID = extraAuth.activeAccountID
        }
        return OtherAccountPlaylistsModel.activeAccountKey(platform: platform, accountID: accountID)
    }

    /// 当前账号自己的歌单 id。其他账号如果再列一次同一份歌单，就必须跳过：
    /// 同一个 Section 里出现两行相同 id，SwiftUI 会把行一起吞掉（表现为网易云歌单全没了）。
    private var ownPlaylistIDs: Set<Int> {
        Set(account.userPlaylists.map(\.id))
    }

    private var ownQQPlaylistIDs: Set<String> {
        // 只有 QQ 是当前激活平台时，`qqAuth` 里的歌单才真的是「我自己」的。
        // 其它平台下 `qqAuth` 留着的是上一个 QQ 会话的残留，拿它的 id 去做排除，
        // 会把已保存 QQ 账号的歌单整段吞掉（表现为「创建的歌单里 QQ 的歌单全没了」）。
        guard account.activePlatform == .qq else { return [] }
        let created: [QQMusicAuth.PlaylistSummary] =
            (settings.showLikedInCreated ? (qqAuth.likedPlaylist.map { [$0] } ?? []) : []) + qqAuth.createdPlaylists
        return Set(created.map(\.id))
    }

    /// 真正要插入「创建的歌单」的其他账号行（已剔除与自己重复的条目）。
    private var visibleOtherAccountPlaylists: [OtherAccountPlaylist] {
        guard libraryShowsOtherAccountsPlaylists else { return [] }
        return OtherAccountPlaylistsModel.excludingOwn(otherAccountPlaylists.playlists,
                                                       ownPlaylistIDs: ownPlaylistIDs,
                                                       ownPlatform: account.activePlatform)
    }

    private var visibleOtherQQRows: [OtherAccountPlaylistsModel.QqRow] {
        guard libraryShowsOtherAccountsPlaylists else { return [] }
        return OtherAccountPlaylistsModel.excludingOwnQQ(otherAccountPlaylists.qqRows,
                                                         ownPlaylistIDs: ownQQPlaylistIDs)
    }

    /// 其他账号歌单是否已有可展示的行（普通平台或 QQ）。
    private var hasOtherAccountRows: Bool {
        !visibleOtherAccountPlaylists.isEmpty || !visibleOtherQQRows.isEmpty
    }

    /// 其他账号的歌单行要放进当前平台的「创建的歌单」里：主平台是 QQ 时放进 QQ 那一段，
    /// 其余情况放进网易云/其它平台那一段，保证同一份数据只出现一次。
    private var otherAccountRowsInNeteaseSection: Bool { account.activePlatform != .qq }

    /// 创建板块和排序面板共用同一组条目。
    enum LibraryCreatedRow: Identifiable {
        case allPlatformLiked
        case local(LocalPlaylist)
        case own(PlaylistSummary)
        case ownQQ(QQMusicAuth.PlaylistSummary)
        case other(OtherAccountPlaylist)
        case otherQQ(OtherAccountPlaylistsModel.QqRow)

        var key: String {
            switch self {
            case .allPlatformLiked: return "local:all-platform-liked"
            case .local(let p): return "local:\(p.id)"
            case .own(let p): return "self:\(p.id)"
            case .ownQQ(let p): return "qq:\(p.id)"
            case .other(let e): return "\(e.platform.rawValue):\(e.playlist.id)"
            case .otherQQ(let e): return "qq:\(e.accountID):\(e.playlist.id)"
            }
        }
        var id: String { key }
        @MainActor func sortItem(ownSource: String? = nil) -> NamedPlaylist {
            switch self {
            case .allPlatformLiked:
                return NamedPlaylist(id: key, name: "全平台收藏", trackCount: 0,
                                     source: "本地聚合", subtitle: "自动汇总各平台收藏",
                                     coverURL: AllPlatformLikedModel.shared.rowCoverURL)
            case .local(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.entries.count,
                                     source: "本地聚合", coverURL: p.coverURL)
            case .own(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.trackCount,
                                     source: ownSource, coverURL: p.coverURL?.resizedImageURL(80))
            case .ownQQ(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.trackCount,
                                     source: ownSource, coverURL: Self.qqCoverURL(p.coverURL))
            case .other(let e):
                return NamedPlaylist(id: key, name: e.playlist.name, trackCount: e.playlist.trackCount,
                                     source: e.platform.displayName, coverURL: e.playlist.coverURL?.resizedImageURL(80))
            case .otherQQ(let e):
                return NamedPlaylist(id: key, name: e.playlist.name, trackCount: e.playlist.trackCount,
                                     source: "QQ 音乐", coverURL: Self.qqCoverURL(e.playlist.coverURL))
            }
        }

        private static func qqCoverURL(_ raw: String) -> URL? {
            raw.isEmpty ? nil : URL(string: raw)
        }
    }

    private var movedLocalRows: [LibraryCreatedRow] {
        var rows: [LibraryCreatedRow] = allLikedInCreated ? [.allPlatformLiked] : []
        rows += localPlaylists.playlists.filter { $0.inCreated == true }.map { .local($0) }
        return rows
    }

    private var localShelfCount: Int {
        localPlaylists.playlists.filter { !libraryShowsCreatedPlaylists || $0.inCreated != true }.count
    }

    private func createdRows(isQQ: Bool) -> [LibraryCreatedRow] {
        var rows: [LibraryCreatedRow]
        if isQQ {
            let own = (settings.showLikedInCreated ? (qqAuth.likedPlaylist.map { [$0] } ?? []) : []) + qqAuth.createdPlaylists
            rows = own.map { .ownQQ($0) }
        } else {
            rows = account.createdPlaylists.map { .own($0) }
        }
        rows += visibleOtherAccountPlaylists.map { .other($0) }
        rows += visibleOtherQQRows.map { .otherQQ($0) }
        rows += movedLocalRows
        return rows
    }

    private func orderedCreatedRows(isQQ: Bool) -> [LibraryCreatedRow] {
        PlaylistOrderStore.ordered(createdRows(isQQ: isQQ), platform: isQQ ? "qq" : "netease", key: \.key)
    }

    /// 展示其他平台歌单时，当前平台自己的歌单也标注平台；关闭时不显示平台。
    private var ownCreatedPlatformSource: String? {
        libraryShowsOtherAccountsPlaylists ? account.activePlatform.displayName : nil
    }

    @ViewBuilder
    private func libraryCreatedRow(_ row: LibraryCreatedRow) -> some View {
        let item = row.sortItem(ownSource: ownCreatedPlatformSource)
        switch row {
        case .allPlatformLiked:
            NavigationLink(value: Destination.allPlatformLiked) {
                HStack(spacing: 12) {
                    Group {
                        if let url = allLikedModel.rowCoverURL {
                            CachedAsyncImage(url: url, animated: false) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.pink.opacity(0.14))
                                    Image(systemName: "heart.fill")
                                        .font(.system(size: 18))
                                        .foregroundStyle(.pink)
                                }
                            }
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.pink.opacity(0.14))
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.pink)
                            }
                        }
                    }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全平台收藏")
                            .font(.subheadline)
                            .lineLimit(1)
                        Text("本地聚合 · 自动汇总各平台收藏")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        case .local(let playlist):
            NavigationLink(value: Destination.localPlaylist(playlist.id)) {
                libraryCreatedLabel(item)
            }
            .modifier(LocalPlaylistDeletionMenu(playlist: playlist))
        case .own(let playlist):
            NavigationLink(value: Destination.createdPlaylist(playlist.id)) {
                libraryCreatedLabel(item)
                    .task(id: playlist.coverURL) { await ImageCache.shared.prefetch(playlist.coverURL?.resizedImageURL(512)) }
            }
        case .other(let entry):
            NavigationLink(value: Destination.otherCreatedPlaylist(entry)) {
                libraryCreatedLabel(item)
                    .task(id: entry.playlist.coverURL) { await ImageCache.shared.prefetch(entry.playlist.coverURL?.resizedImageURL(512)) }
            }
        case .ownQQ(let playlist):
            NavigationLink(value: Destination.createdQQPlaylist(playlist)) {
                libraryCreatedLabel(item)
            }
        case .otherQQ(let row):
            NavigationLink(value: Destination.createdQQSavedPlaylist(row)) {
                libraryCreatedLabel(item)
            }
        }
    }

    @ScaledMetric(relativeTo: .body) private var libraryMusicSize: CGFloat = 17

    private func libraryCreatedLabel(_ item: NamedPlaylist) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: item.coverURL, animated: false)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.subheadline).lineLimit(1)
                Group {
                    if let source = item.source { Text("\(item.trackCount) 首 · \(source)") }
                    else { Text("\(item.trackCount) 首") }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
    }

    /// “我的音乐”那一组行的顺序与开关，读的是设置里同一批 AppStorage 键。
    private var libraryRowOrder: [String] {
        let all = ["liked", "localPlaylists", "daily", "recents", "collections", "downloads", "cloud", "rank"]
        var order = libraryOrder.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !order.contains("localPlaylists") {
            if let idx = order.firstIndex(of: "liked") {
                order.insert("localPlaylists", at: idx + 1)
            } else {
                order.insert("localPlaylists", at: 0)
            }
        }
        return all
            .sorted { (order.firstIndex(of: $0) ?? 99) < (order.firstIndex(of: $1) ?? 99) }
            .filter(libraryRowEnabled)
    }

    private func libraryRowEnabled(_ key: String) -> Bool {
        switch key {
        case "liked": return libraryShowsLiked
        case "localPlaylists": return libraryShowsLocalPlaylists
        case "daily": return libraryShowsDaily
        case "recents": return libraryShowsRecents
        case "rank": return libraryShowsRank
        case "collections": return libraryShowsCollections
        case "downloads": return libraryShowsDownloads
        case "cloud": return libraryShowsCloud
        default: return true
        }
    }


    private func isLibraryRowVisible(_ key: String) -> Bool {
        switch key {
        case "liked": return account.likedSongsPlaylist != nil
        case "localPlaylists": return true
        case "daily": return account.activePlatform != .qishui
        case "recents", "rank", "collections", "downloads": return true
        case "cloud": return account.activePlatform == .netease || account.activePlatform == .kugou
        default: return false
        }
    }

    private func isQQLibraryRowVisible(_ key: String) -> Bool {
        switch key {
        case "liked": return qqAuth.likedPlaylist != nil
        case "localPlaylists", "daily", "recents", "rank", "collections", "downloads": return true
        default: return false
        }
    }

    @ViewBuilder
    private func libraryRow(_ key: String) -> some View {
        switch key {
        case "liked":
            if let liked = account.likedSongsPlaylist {
                NavigationLink(value: Destination.playlist(liked.id)) {
                    HStack {
                        Label {
                            Text("我喜欢的音乐").foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "heart.fill").foregroundStyle(Theme.heartColor)
                        }
                        Spacer()
                        Text("\(liked.trackCount) 首")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case "localPlaylists":
            NavigationLink(value: Destination.localPlaylists) {
                HStack {
                    Label("本地聚合", systemImage: "square.stack.3d.up.fill")
                    Spacer()
                    if localShelfCount > 0 {
                        Text("\(localShelfCount) 个")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        case "daily":
            if account.activePlatform != .qishui {
                NavigationLink(value: Destination.daily) {
                    Label("每日推荐", systemImage: "calendar")
                }
            }
        case "recents":
            NavigationLink(value: Destination.recents) {
                Label("最近播放", systemImage: "clock.fill")
            }
        case "rank":
            NavigationLink(value: Destination.listeningRank) {
                Label("听歌排行", systemImage: "chart.bar.xaxis")
            }
        case "collections":
            NavigationLink(value: Destination.collections) {
                Label("我的收藏", systemImage: "star.fill")
            }
        case "downloads":
            NavigationLink(value: Destination.downloaded) {
                Label("我的下载", systemImage: "arrow.down.circle.fill")
            }
        case "cloud":
            if account.activePlatform == .netease || account.activePlatform == .kugou {
                NavigationLink(value: Destination.cloud) {
                    Label("音乐云盘", systemImage: "icloud.fill")
                }
            }
        default:
            EmptyView()
        }
    }

    @Environment(\.presentSettingsSheet) private var presentSettingsSheet
    @Environment(\.openSearch) private var openSearch
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var localPlaylists = LocalPlaylistStore.shared
    @State private var showNewPlaylist = false
    @State private var showNewLocalPlaylist = false
    @State private var newLocalPlaylistName = ""
    /// 「歌单排序」面板（对齐安卓端那个）：只在「创建的歌单」表头出现。
    @State private var showPlaylistSort = false
    @State private var showGuestPlaylistSort = false
    /// QQ 账号那一段的歌单排序面板（键前缀 `qq:`）。
    @State private var showQQPlaylistSort = false
    @State private var newPlaylistName = ""

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geo in
                let split = HomeView.splitsLandscape(geo.size)
                Group {
                    if split {
                        // 横屏：左栏用户信息 + 我的音乐，右栏创建/收藏的歌单，
                        // 两栏各是独立 List，滚动互不影响（与「推荐」页同一套判断）。
                        HStack(alignment: .top, spacing: 0) {
                            libraryList(columns: .left)
                                .frame(width: Self.libraryColumnWidth(in: geo.size))
                            libraryList(columns: .right)
                        }
                    } else {
                        libraryList(columns: .all)
                    }
                }
                // 横竖屏切换时列结构会重建，其他账号的歌单经常在这一下没跟上
                // （表现为「只显示当前平台，转一次竖屏再回来才齐」）。这里强制重取一次。
                .onChange(of: split) { _ in
                    Task {
                        await otherAccountPlaylists.reload(
                            enabled: libraryShowsOtherAccountsPlaylists,
                            hiddenScopes: OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes),
                            excludingAccountKey: activeAccountKey,
                            signature: otherAccountsTaskKey,
                            force: true
                        )
                    }
                }
            }
            #else
            libraryList(columns: .all)
            #endif
        }
        .navigationTitle("我的")
        .task { allLikedModel.load() }
        // 其他账号的歌单与当前平台无关，挂在这里保证任何平台分支下都会加载一次。
        .onReceive(NotificationCenter.default.publisher(for: PlaylistAddition.notification)) { note in
            guard let change = note.object as? PlaylistAddition,
                  OtherAccountPlaylistsModel.scopeKey(platform: change.platform, accountID: change.accountID) != activeAccountKey else { return }
            Task {
                await otherAccountPlaylists.reload(enabled: libraryShowsOtherAccountsPlaylists,
                    hiddenScopes: OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes),
                    excludingAccountKey: activeAccountKey, signature: otherAccountsTaskKey, force: true)
            }
        }
        .task(id: otherAccountsTaskKey) {
            await otherAccountPlaylists.reload(
                enabled: libraryShowsOtherAccountsPlaylists,
                hiddenScopes: OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes),
                excludingAccountKey: activeAccountKey,
                signature: otherAccountsTaskKey
            )
        }
        .toolbar {
            if #available(iOS 26.0, *), customGlass {
                ToolbarItem(placement: .topBarTrailing) {
                    libraryActions
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background { AnyuGlassSurface(shape: Capsule()) }
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarTrailing) { libraryActions }
            }
        }
        .task(id: scenePhase == .active ? account.authenticatedAccountID : nil) {
            hasUnreadMessages = false
            guard scenePhase == .active, let owner = account.authenticatedAccountID else { return }
            while !Task.isCancelled {
                if let binding = MusicClient.shared.authenticationFingerprint {
                    do {
                        let unread = try await MusicAPI.hasUnreadPrivateMessages(binding: binding)
                        guard !Task.isCancelled, account.authenticatedAccountID == owner else { return }
                        if MusicClient.shared.authenticationFingerprint == binding {
                            hasUnreadMessages = unread
                        }
                    } catch { }
                }
                do { try await Task.sleep(nanoseconds: 30_000_000_000) }
                catch { return }
            }
        }
        .alert("新建歌单", isPresented: $showNewPlaylist) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespaces)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    if !account.hasAuthCookie && qqAuth.isLoggedIn {
                        let created = try? await qqAuth.createPlaylist(name: name)
                        ToastCenter.shared.show(created != nil ? "已创建歌单「\(name)」" : "创建歌单失败")
                        return
                    }
                    do {
                        try await MusicAPI.createPlaylist(name: name, isPrivate: false)
                        await account.refreshLibrary()
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        }
        .alert("新建本地聚合歌单", isPresented: $showNewLocalPlaylist) {
            TextField("歌单名称", text: $newLocalPlaylistName)
            Button("创建") {
                let name = newLocalPlaylistName.trimmingCharacters(in: .whitespaces)
                newLocalPlaylistName = ""
                guard !name.isEmpty else { return }
                guard localPlaylists.createPlaylist(name: name) != nil else { return }
                ToastCenter.shared.show("已创建本地聚合歌单「\(name)」")
            }
            Button("取消", role: .cancel) { newLocalPlaylistName = "" }
        }
        .sheet(isPresented: $showGuestPlaylistSort) {
            PlaylistSortView(platform: "guest", items: movedLocalRows.map { $0.sortItem() })
        }
        .sheet(isPresented: $showQQPlaylistSort) {
            PlaylistSortView(
                platform: "qq",
                items: createdRows(isQQ: true).map { $0.sortItem(ownSource: ownCreatedPlatformSource) },
                onCreate: { showQQPlaylistSort = false; showNewPlaylist = true }
            )
        }
        .sheet(isPresented: $showPlaylistSort) {
            PlaylistSortView(
                platform: "netease",
                items: createdRows(isQQ: false).map { $0.sortItem(ownSource: ownCreatedPlatformSource) },
                onCreate: { showPlaylistSort = false; showNewPlaylist = true }
            )
        }
    }

    private var libraryActions: some View {
        HStack(spacing: 12) {
            if showQuickAccount {
                Button {
                    showQuickAccountPopover.toggle()
                } label: {
                    Image(systemName: "person.2")
                }
                .accessibilityLabel("快速切换账号")
                .popover(isPresented: $showQuickAccountPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    QuickAccountList(showQuickAccountPopover: $showQuickAccountPopover)
                }
            }
            // 私信入口只留给网易云：QQ 音乐那套顶栏不放私信。
            if showQuickMessages && account.activePlatform == .netease {
                NavigationLink(value: Destination.messages) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .overlay(alignment: .topTrailing) {
                            if hasUnreadMessages {
                                Circle().fill(.red).frame(width: 8, height: 8)
                                    .offset(x: 4, y: -3)
                                    .accessibilityHidden(true)
                            }
                        }
                }
                .accessibilityLabel(hasUnreadMessages ? "私信，有未读消息" : "私信")
            }
            if showQuickSearch {
                Button {
                    openSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("搜索音乐")
                .accessibilityIdentifier("library-search-button")
            }
            Button {
                presentSettingsSheet()
            } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("设置")
        }
    }

    /// 左栏宽度 = 底栏播放器胶囊的右边缘，和安卓端 `--player-edge` 同一条公式。
    static func libraryColumnWidth(in size: CGSize) -> CGFloat {
        12 + min(336, max(218, (size.width - 24) * 0.38))
    }

    @ViewBuilder
    private func libraryList(columns: HomeColumn) -> some View {
        if #available(iOS 26.0, *), libraryGlassOn {
            glassLibrary(columns: columns)
        } else {
            List {
                librarySections(columns: columns)
                if columns != .left {
                    Section {
                        PlayerClearanceSpacer()
                            .listRowBackground(Color.clear)
                    }
                }
            }
            .environment(\.defaultMinListRowHeight, 54)
            .scrollContentBackground(libraryGlassOn ? .hidden : .automatic)
            .modifier(LibraryRowSpacing(enabled: libraryGlassOn))
        }
    }

    @available(iOS 26.0, *)
    private func glassLibrary(columns: HomeColumn) -> some View {
        // One glass surface per section, but no shared List row that can activate multiple links.
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(sections: librarySections(columns: columns)) { section in
                    if !section.content.isEmpty {
                        let rowMinHeight = section.containerValues.libraryRowMinHeight ?? (section.header.isEmpty ? 44 : 54)
                        VStack(alignment: .leading, spacing: 8) {
                            if !section.header.isEmpty {
                                HStack {
                                    ForEach(section.header) { $0 }
                                }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .accessibilityAddTraits(.isHeader)
                            }

                            VStack(spacing: 0) {
                                ForEach(section.content) { row in
                                    row.frame(maxWidth: .infinity, minHeight: rowMinHeight, alignment: .leading)
                                        .padding(.horizontal, 16)
                                }
                            }
                            .padding(.vertical, section.header.isEmpty ? 8 : 0)
                            .buttonStyle(LibraryGlassRowButtonStyle(showsChevron: !section.header.isEmpty, minHeight: rowMinHeight))
                            .navigationLinkIndicatorVisibility(.hidden)
                            .appGlassEffect(.clear, in: RoundedRectangle(cornerRadius: 24))
                        }
                    }
                }
                if columns != .left {
                    PlayerClearanceSpacer()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func librarySections(columns: HomeColumn) -> some View {
        Group {
            // Profile / Login header
            if columns != .right { Section {
                Group {
                SyncedLoginButtons()
                    // 打开「我的」时补刷一次会员状态：登录那次若失败（网络抖动、
                    // token 还没落盘），徽章会一直空着——和 Coda 的 refreshMemberships() 对齐。
                    .task { await extraAuth.refreshMemberships() }
                if let profile = extraAuth.syntheticProfile ?? account.profile {
                    HStack(spacing: 14) {
                        CachedAsyncImage(url: profile.avatarUrl?.resizedImageURL(128))
                            .frame(width: 52, height: 52)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(profile.nickname)
                                    .font(.headline)
                                if !extraAuth.isLoggedIn && profile.vipType > 0 {
                                    VIPBadge()
                                }
                            }
                            let subtitle = extraAuth.activeOfflineScope.map {
                                settings.displayedMembershipProfileBio(forKey: $0,
                                    vipBadge: extraAuth.vipBadge.isEmpty ? "会员状态未知" : extraAuth.vipBadge)
                            } ?? settings.displayedProfileBio(for: profile)
                            if let bio = subtitle, !bio.isEmpty {
                                Text(bio)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                } else if qqAuth.isLoggedIn {
                    HStack(spacing: 14) {
                        if let url = URL(string: qqAuth.avatarURL), !qqAuth.avatarURL.isEmpty {
                            CachedAsyncImage(url: url)
                                .frame(width: 52, height: 52)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.fill")
                                .font(.system(size: 25))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 52, height: 52)
                                .background(Color.primary.opacity(0.06), in: Circle())
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(qqAuth.nickname.isEmpty ? "QQ音乐用户" : qqAuth.nickname)
                                .font(.headline)
                            Text(settings.displayedQQProfileBio(uin: qqAuth.uin, vipBadge: qqAuth.vipBadge))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 4)
                    .task(id: qqAuth.uin) {
                        await qqAuth.refreshLibrary()
                    }
                } else {
                    Button {
                        showLogin = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.fill")
                                .font(.system(size: 25))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 52, height: 52)
                                .background(Color.primary.opacity(0.06), in: Circle())
                                .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text("登录账号")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text("同步我喜欢的音乐、歌单与每日推荐")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
                }
                .libraryGlassRow(libraryGlassOn)
            }
            }

            if !account.hasAuthCookie && !qqAuth.isLoggedIn && !extraAuth.isLoggedIn, columns != .right {
                let guestRows = libraryRowOrder.filter { $0 == "localPlaylists" || $0 == "downloads" }
                if !guestRows.isEmpty {
                    Section("我的音乐") {
                        ForEach(guestRows, id: \.self) { key in
                            libraryRow(key)
                        }
                        .font(.system(size: libraryMusicSize))
                        .libraryGlassRow(libraryGlassOn)
                    }
                    .modifier(LibrarySectionRowMinHeight(height: 46))
                }
            }

            if !account.hasAuthCookie && !qqAuth.isLoggedIn && !extraAuth.isLoggedIn,
               columns != .left, libraryShowsCreatedPlaylists, !movedLocalRows.isEmpty {
                Section {
                    ForEach(PlaylistOrderStore.ordered(movedLocalRows, platform: "guest", key: \.key)) { row in
                        libraryCreatedRow(row)
                    }
                    .libraryGlassRow(libraryGlassOn)
                } header: {
                    HStack {
                        Text("创建的歌单")
                        Spacer()
                        Button { showGuestPlaylistSort = true } label: {
                            Image(systemName: "arrow.up.arrow.down")
                        }.accessibilityLabel("歌单排序")
                    }
                }
            }

            if !account.hasAuthCookie && qqAuth.isLoggedIn {
                let visibleQQRows = libraryRowOrder.filter(isQQLibraryRowVisible)
                if columns != .right, !visibleQQRows.isEmpty {
                    Section("我的音乐") {
                        ForEach(visibleQQRows, id: \.self) { key in
                            switch key {
                            case "liked":
                                if libraryShowsLiked, let liked = qqAuth.likedPlaylist {
                                    NavigationLink(value: Destination.createdQQPlaylist(liked)) {
                                        HStack {
                                            Label {
                                                Text("我喜欢的音乐")
                                                    .foregroundStyle(.primary)
                                            } icon: {
                                                Image(systemName: "heart.fill")
                                                    .foregroundStyle(Color(red: 1.0, green: 77 / 255, blue: 109 / 255))
                                            }
                                            Spacer()
                                            Text("\(liked.trackCount) 首")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            case "localPlaylists":
                                if libraryShowsLocalPlaylists {
                                    NavigationLink(value: Destination.localPlaylists) {
                                        HStack {
                                            Label { Text("本地聚合") } icon: { Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.primary) }
                                            Spacer()
                                            if localShelfCount > 0 {
                                                Text("\(localShelfCount) 个")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            case "daily":
                                if libraryShowsDaily {
                                    NavigationLink(value: Destination.daily) {
                                        Label { Text("每日推荐") } icon: { Image(systemName: "calendar").foregroundStyle(.primary) }
                                    }
                                }
                            case "recents":
                                if libraryShowsRecents {
                                    NavigationLink(value: Destination.recents) {
                                        Label { Text("最近播放") } icon: { Image(systemName: "clock.fill").foregroundStyle(.primary) }
                                    }
                                }
                            case "rank":
                                if libraryShowsRank {
                                    NavigationLink(value: Destination.listeningRank) {
                                        Label { Text("听歌排行") } icon: { Image(systemName: "chart.bar.xaxis").foregroundStyle(.primary) }
                                    }
                                }
                            case "collections":
                                if libraryShowsCollections {
                                    NavigationLink(value: Destination.collections) {
                                        Label { Text("我的收藏") } icon: { Image(systemName: "star.fill").foregroundStyle(.primary) }
                                    }
                                }
                            case "downloads":
                                if libraryShowsDownloads {
                                    NavigationLink(value: Destination.downloaded) {
                                        Label { Text("我的下载") } icon: { Image(systemName: "arrow.down.circle.fill").foregroundStyle(.primary) }
                                    }
                                }
                            default:
                                EmptyView()
                            }
                        }
                        .font(.system(size: libraryMusicSize))
                        .libraryGlassRow(libraryGlassOn)
                    }
                    .modifier(LibrarySectionRowMinHeight(height: 46))
                }
                let qqCreatedLists: [QQMusicAuth.PlaylistSummary] =
                    (settings.showLikedInCreated ? (qqAuth.likedPlaylist.map { [$0] } ?? []) : [])
                    + qqAuth.createdPlaylists
                if columns != .left, libraryShowsCreatedPlaylists,
                   !qqCreatedLists.isEmpty || !movedLocalRows.isEmpty || (hasOtherAccountRows && !otherAccountRowsInNeteaseSection) {
                    Section {
                        ForEach(orderedCreatedRows(isQQ: true)) { row in
                            libraryCreatedRow(row)
                        }
                        .libraryGlassRow(libraryGlassOn)
                    } header: {
                        HStack {
                            Text("创建的歌单")
                            Spacer()
                            Button {
                                showQQPlaylistSort = true
                            } label: {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .accessibilityLabel("歌单排序")
                            Button {
                                showNewPlaylist = true
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                        }
                    }
                }
                if columns != .left, libraryShowsCollectedPlaylists, !qqAuth.collectedPlaylists.isEmpty {
                    Section("收藏的歌单") {
                        ForEach(qqAuth.collectedPlaylists) { playlist in
                            NavigationLink(value: Destination.createdQQPlaylist(playlist)) {
                                HStack(spacing: 12) {
                                    CachedAsyncImage(url: URL(string: playlist.coverURL), animated: false)
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) 首")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .libraryGlassRow(libraryGlassOn)
                    }
                }
            }

            if account.hasAuthCookie || extraAuth.isLoggedIn {
                let visibleMusicRows = libraryRowOrder.filter(isLibraryRowVisible)
                if columns != .right, !visibleMusicRows.isEmpty {
                    Section("我的音乐") {
                        ForEach(visibleMusicRows, id: \.self) { key in
                            libraryRow(key)
                        }
                        .font(.system(size: libraryMusicSize))
                        .libraryGlassRow(libraryGlassOn)
                    }
                    .modifier(LibrarySectionRowMinHeight(height: 46))
                }

                if columns != .left, libraryShowsCreatedPlaylists {
                    if !account.createdPlaylists.isEmpty || extraAuth.isLoggedIn || hasOtherAccountRows || !movedLocalRows.isEmpty {
                        Section {
                            ForEach(orderedCreatedRows(isQQ: false)) { row in
                                libraryCreatedRow(row)
                            }
                            .libraryGlassRow(libraryGlassOn)
                        } header: {
                            HStack {
                                Text("创建的歌单")
                                Spacer()
                                Button {
                                    showPlaylistSort = true
                                } label: {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .accessibilityLabel("歌单排序")
                                Button {
                                    showNewPlaylist = true
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                        }
                    }
                }

                if columns != .left, libraryShowsCollectedPlaylists, !account.subscribedPlaylists.isEmpty {
                    Section("收藏的歌单") {
                        ForEach(account.subscribedPlaylists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                HStack(spacing: 12) {
                                    CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(120), animated: false)
                                        .task(id: playlist.coverURL) { await ImageCache.shared.prefetch(playlist.coverURL?.resizedImageURL(512)) }
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                        Text("\(playlist.trackCount) 首")
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .libraryGlassRow(libraryGlassOn)
                    }
                }
            }
        }
    }
}

/// `listRowSpacing` 是 iOS 17 才有的 List 修饰符，低版本保持默认间距。
private struct LibraryRowSpacing: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.listRowSpacing(enabled ? 0 : nil)
        } else {
            content
        }
    }
}

/// 横竖屏分别使用自己的图片或视频。
/// 仅图片保留阅读遮罩，视频按原色显示。
struct LibraryWallpaperBackground: View {
    let portrait: Data
    let landscape: Data
    let enabled: Bool
    let engine: WallpaperMoviePlayer
    let active: Bool
    let play: Bool
    var landscapeOverride: Bool? = nil
    @AppStorage("libraryVideoPortrait") private var portraitMovie = ""
    @AppStorage("libraryVideoLandscape") private var landscapeMovie = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let landscapeMode = landscapeOverride ?? (geo.size.width > geo.size.height)
            let data = landscapeMode ? landscape : portrait
            let movie = landscapeMode ? landscapeMovie : portraitMovie
            let shade = colorScheme == .dark ? Color.black.opacity(0.34) : Color.white.opacity(0.26)
            if enabled, active, let url = WallpaperMovies.url(movie) {
                WallpaperMovieSurface(engine: engine, url: url, play: play)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            } else if enabled, let image = LibraryWallpaperCache.image(data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .overlay(shade)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Clears the root NavigationStack's opaque UIKit backing so the single fixed
/// wallpaper behind `customTabContent`'s ZStack stays visible and stationary
/// across tab switches without disturbing pushed detail pages.
private struct TransparentNavigationStackBacking: UIViewControllerRepresentable {
    let enabled: Bool

    func makeUIViewController(context: Context) -> BackingController {
        let controller = BackingController()
        controller.enabled = enabled
        return controller
    }

    func updateUIViewController(_ controller: BackingController, context: Context) {
        controller.enabled = enabled
        controller.apply()
    }

    final class BackingController: UIViewController {
        var enabled = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            apply()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            apply()
        }

        func apply() {
            guard let nav = navigationController else { return }
            let rootHost = nav.viewControllers.first
            if enabled {
                nav.view.backgroundColor = .clear
                nav.view.isOpaque = false
                rootHost?.view.backgroundColor = .clear
                rootHost?.view.isOpaque = false
                var current = view.superview
                while let node = current {
                    node.backgroundColor = .clear
                    node.isOpaque = false
                    if node === rootHost?.view || node === nav.view { break }
                    current = node.superview
                }
            } else {
                nav.view.backgroundColor = nil
                rootHost?.view.backgroundColor = nil
            }
        }
    }
}

/// 壁纸 Data → UIImage 的解码缓存：body 每帧重算时不重复解码几 MB 的 JPEG。
enum LibraryWallpaperCache {
    private static let cache = NSCache<NSString, UIImage>()
    static func image(_ data: Data) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let key = "\(data.count)-\(data.hashValue)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

private struct LibraryGlassRowButtonStyle: ButtonStyle {
    let showsChevron: Bool
    var minHeight: CGFloat? = nil

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
            Spacer(minLength: 0)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: minHeight ?? (showsChevron ? 54 : 44))
        .foregroundStyle(.primary)
        .contentShape(Rectangle())
        .opacity(configuration.isPressed ? 0.7 : 1)
        .trackFeedbackPress(configuration.isPressed)
    }
}

@available(iOS 18.0, *)
private extension ContainerValues {
    @Entry var libraryRowMinHeight: CGFloat? = nil
}

private struct LibrarySectionRowMinHeight: ViewModifier {
    let height: CGFloat
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .containerValue(\.libraryRowMinHeight, height)
                .environment(\.defaultMinListRowHeight, height)
        } else {
            content
                .environment(\.defaultMinListRowHeight, height)
        }
    }
}

private extension View {
    @ViewBuilder func libraryGlassRow(_ on: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else if on {
            listRowBackground(Color.clear.appMaterial(.thinMaterial, in: Rectangle()))
                .listRowSeparator(.hidden)
                .listSectionSeparator(.hidden)
        } else {
            self
        }
    }
}
#endif

/// 歌词框的单曲进度填充：主题色半透明从左到右按 progress/duration 比例铺满。
/// 只观察播放时钟（现有约 0.45 秒一 tick），重绘范围只有这一层，
/// 不拖整个底栏；tick 之间用等长线性动画补平，暂停时 tick 停、填充随之停住。
private struct LyricProgressFill: View {
    @ObservedObject var clock: PlaybackClock
    @ObservedObject private var settings = SettingsManager.shared
    let duration: TimeInterval

    private var fraction: CGFloat {
        guard settings.lyricProgressFillEnabled, duration > 0 else { return 0 }
        return min(max(CGFloat(clock.progress / duration), 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(Theme.accent.opacity(settings.lyricProgressFillOpacity))
                .frame(width: geo.size.width * fraction)
                .animation(.linear(duration: 0.45), value: fraction)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 迷你播放器下方的歌词条：两排，整句按宽度折行；逐字进度走过上面那一排时
/// 整条上滑一行，下一句顺势接上（和安卓端 `.lyric-bar` 是同一套行为）。
private struct LyricStripPill: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @AppStorage("lyricBarAlignment") private var lyricBarAlignment = "center"

    private static let fontSize: CGFloat = 15
    private static let rowHeight: CGFloat = 24
    private static let sidePadding: CGFloat = 22
    @AppStorage(SettingsManager.Keys.lyricsFontName) private var lyricsFontName = ""

    private var lyricFont: PlatformFont {
        LyricFont.customPlatformFont(size: Self.fontSize, systemWeight: .semibold)
            ?? .systemFont(ofSize: Self.fontSize, weight: .semibold)
    }

    /// 一排：整句，或整句里放得下的一段（与安卓 `lyricPlan` 的 row 同构）。
    private struct Row: Identifiable {
        let index: Int
        let start: TimeInterval
        let text: String
        let words: [LyricWord]
        let line: LyricLine
        var id: Int { index }
    }

    @State private var rows: [Row] = []
    /// 当前排。以前由 `TimelineView(.animation(minimumInterval: 1/30))` 每帧算一次，
    /// 等于 30fps 重算整列歌词（N 排 Text/KaraokeLine）——玻璃胶囊每秒被重采样 30 次，
    /// 真机上就是「歌词卡、点不动」。现在只在换排时改一次。
    @State private var cursorIndex = 0
    /// 底栏正在展开/收缩的那 0.36 秒。此时胶囊宽度每帧在变、玻璃每帧重采样，
    /// 逐字擦亮的 display link 再插一脚就是同一帧里三份活。
    var morphing: Bool = false
    var body: some View {
        content
            .environment(\.dynamicTypeSize, .large)
            .frame(height: 64)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("歌词：\(currentText)")
    }

    /// 换排检测：0.1s 足够（歌词最短一排也有几百毫秒），
    /// 比 30fps 少 300 倍的 SwiftUI 重算，而肉眼只差最多 0.1s。
    private static let cursorTicker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var content: some View {
        GeometryReader { geo in
            let maxWidth = max(1, geo.size.width - Self.sidePadding * 2)
            // 裁剪只隐藏画面；整列歌词上移时也不能拦截胶囊外的触控。
            track
                .allowsHitTesting(false)
                .padding(.horizontal, Self.sidePadding)
                .padding(.vertical, max(0, (64 - Self.rowHeight * 2) / 2))
                // 只在歌/行数/宽度/字体变化时重排，不在每帧里量字。
                .task(id: signature(width: maxWidth)) {
                    rows = Self.plan(lines: player.lyrics?.lines ?? [], maxWidth: maxWidth, font: lyricFont)
                    cursorIndex = cursor
                }
                .onReceive(Self.cursorTicker) { _ in
                    // 播放页盖在上面 / 没在播：换排检测没必要跑。
                    guard !player.showNowPlaying, player.isPlaying else { return }
                    let k = cursor
                    if k != cursorIndex {
                        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.36)) {
                            cursorIndex = k
                        }
                    }
                }
                .onChange(of: player.currentTrack?.id) { _ in cursorIndex = 0 }
        }
    }

    private func signature(width: CGFloat) -> String {
        "\(player.currentTrack?.id ?? -1)|\(player.lyrics?.lines.count ?? 0)|\(Int(width.rounded()))|\(lyricsFontName)"
    }

    /// 视口两排：当前排 + 下一排；当前排换到下一排时整体上移一行（纯位移平移，不闪烁）。
    private var track: some View {
        let k = cursorIndex
        let from = max(0, k - 2)
        let to = min(rows.count - 1, k + 2)
        let visible = (from <= to && !rows.isEmpty) ? Array(rows[from...to]) : []
        return ZStack(alignment: .top) {
            if rows.isEmpty {
                Text(placeholderText)
                    .font(Font(lyricFont))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: rowAlignment)
                    .frame(height: Self.rowHeight * 2, alignment: .center)
            } else {
                ZStack(alignment: .top) {
                    ForEach(visible) { row in
                        rowView(row, isCurrent: row.index == k)
                            .frame(maxWidth: .infinity, alignment: rowAlignment)
                            .frame(height: Self.rowHeight, alignment: rowAlignment)
                            .offset(y: CGFloat(row.index) * Self.rowHeight)
                            .transaction { $0.animation = nil }
                    }
                }
                .modifier(SlideOffset(k: CGFloat(k), height: Self.rowHeight))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .frame(height: Self.rowHeight * 2, alignment: .top)
        .clipped()
    }

    /// 最后一个 `start <= 播放时间` 的排；和安卓的 `k` 一致。
    private var cursor: Int {
        guard !rows.isEmpty else { return 0 }
        let pos = player.livePlaybackTime
        var k = 0
        for (index, row) in rows.enumerated() where row.start <= pos {
            k = index
        }
        return min(k, rows.count - 1)
    }

    @ViewBuilder private func rowView(_ row: Row, isCurrent: Bool) -> some View {
        if isCurrent, row.words.count > 1 {
            KaraokeLyricLine(line: row.line, words: row.words, size: Self.fontSize,
                             weight: .semibold, color: .primary,
                             alignment: textAlignment,
                             // 三条停摆条件：不在播、底栏正在形变、播放页盖在上面。
                             // 停下时 `update` 会重绘一次，画面冻在当前进度，落位后接着走。
                             playing: player.isPlaying && !morphing && !player.showNowPlaying)
        } else {
            Text(row.text.isEmpty ? " " : row.text)
                .font(Font(lyricFont))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
    }

    /// 安卓 `lyricPlan`：逐字有的按词折排、没有的按字折排；
    /// 每排记自己的开始时间，拆成几排就按几个时间点上移。
    private static func plan(lines: [LyricLine], maxWidth: CGFloat, font: PlatformFont) -> [Row] {
        guard !lines.isEmpty else { return [] }
        var rows: [Row] = []
        for (n, line) in lines.enumerated() {
            let next = lines.indices.contains(n + 1) ? lines[n + 1] : nil
            let words = line.words ?? []

            if words.count < 2 {
                var chunks: [String] = []
                var starts: [Int] = []
                var cur = ""
                var used: CGFloat = 0
                var charsBefore = 0
                for ch in line.text {
                    let w = measure(String(ch), font: font)
                    if !cur.isEmpty, used + w > maxWidth {
                        chunks.append(cur)
                        starts.append(charsBefore)
                        charsBefore += cur.count
                        cur = ""
                        used = 0
                    }
                    cur.append(ch)
                    used += w
                }
                if !cur.isEmpty {
                    chunks.append(cur)
                    starts.append(charsBefore)
                }
                if chunks.isEmpty {
                    chunks.append("")
                    starts.append(0)
                }

                // 详情页对没有逐字时间的行是按字数线性擦亮的，
                // 所以每排也要按「这排第一个字在一整句里的位置」取时间，
                // 而不是把时长按排数均分 —— 否则字对不上。
                let span = max(1, (next?.time ?? line.time + 4000) - line.time)
                let total = max(1, line.text.count)
                for (offset, chunk) in chunks.enumerated() {
                    let start = line.time + span * Double(starts[offset]) / Double(total)
                    rows.append(Row(index: rows.count,
                                    start: start,
                                    text: chunk,
                                    words: [],
                                    line: LyricLine(id: line.id * 100 + offset,
                                                    time: start,
                                                    end: next?.time ?? line.end,
                                                    text: chunk)))
                }
            } else {
                var group: [LyricWord] = []
                var used: CGFloat = 0
                for word in words {
                    let w = measure(word.text, font: font)
                    if !group.isEmpty, used + w > maxWidth {
                        rows.append(piece(group, of: line, index: rows.count))
                        group = []
                        used = 0
                    }
                    group.append(word)
                    used += w
                }
                if !group.isEmpty { rows.append(piece(group, of: line, index: rows.count)) }
            }
        }
        return rows
    }

    private static func piece(_ group: [LyricWord], of line: LyricLine, index: Int) -> Row {
        let start = group.first?.start ?? line.time
        let text = group.map(\.text).joined()
        return Row(index: index,
                   start: start,
                   text: text,
                   words: group,
                   line: LyricLine(id: line.id * 100 + index,
                                   time: start,
                                   end: group.last?.end ?? line.end,
                                   text: text,
                                   words: group))
    }

    private static func measure(_ text: String, font: PlatformFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    private var placeholderText: String {
        guard let lyrics = player.lyrics else { return "暂无歌词" }
        return lyrics.lines.isEmpty ? "纯音乐，请欣赏" : "暂无歌词"
    }

    private var rowAlignment: Alignment {
        switch lyricBarAlignment {
        case "center": return .center
        case "right": return .trailing
        default: return .leading
        }
    }

    private var textAlignment: NSTextAlignment {
        switch lyricBarAlignment {
        case "center": return .center
        case "right": return .right
        default: return .left
        }
    }

    private var currentText: String {
        let lines = player.lyrics?.lines ?? []
        guard let index = lyricsCursor.activeIndex, lines.indices.contains(index) else {
            return lines.isEmpty ? "暂无歌词" : (player.currentTrack?.name ?? "")
        }
        return lines[index].text.isEmpty ? "…" : lines[index].text
    }
}

/// 只让位移参与动画：安卓端的上滑是纯 `translate3d` 过渡，
/// 用 `.offset` + 隐式动画会把同层内容的出现/变色也一起淡入。
private struct SlideOffset: ViewModifier, Animatable {
    var k: CGFloat
    let height: CGFloat

    var animatableData: CGFloat {
        get { k }
        set { k = newValue }
    }

    func body(content: Content) -> some View {
        content.offset(y: -k * height)
    }
}

/// 底栏覆盖层报告不受键盘影响的尺寸，不用几何测量包住页面。
private struct MiniPlayerFramePreference: PreferenceKey {
    static var defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        if let next = nextValue() { value = next }
    }
}

private struct InterfaceSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

#if os(iOS)
/// Observe completed taps without delaying controls or claiming scroll gestures.
private struct TouchFeedbackHost: UIViewRepresentable {
    final class Host: UIView, UIGestureRecognizerDelegate {
        private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(feedback))
        private var startedAt: TimeInterval = 0
        private var interactive = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tap.view?.removeGestureRecognizer(tap)
            tap.cancelsTouchesInView = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            window?.addGestureRecognizer(tap)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard AppTouchFeedback.enabled, let view = touch.view, let window = touch.window else { return false }
            startedAt = touch.timestamp
            interactive = isAction(view, at: touch.location(in: window), window: window)
            return true
        }

        private func isAction(_ view: UIView, at point: CGPoint, window: UIWindow) -> Bool {
            var current: UIView? = view
            while let candidate = current {
                guard candidate.isUserInteractionEnabled, !candidate.accessibilityTraits.contains(.notEnabled) else { return false }
                if let control = candidate as? UIControl {
                    guard control.isEnabled else { return false }
                    if control is UISwitch || control is UISlider || control is UISegmentedControl {
                        // Drags can change the value without completing a tap.
                        let action = #selector(valueChanged(_:))
                        control.removeTarget(self, action: action, for: .valueChanged)
                        control.addTarget(self, action: action, for: .valueChanged)
                        return false
                    }
                    return control is UIButton || control is UITextField || !control.allControlEvents.isEmpty || isActionElement(control)
                }
                if isActionElement(candidate) { return true }
                current = candidate.superview
            }

            // A SwiftUI button or link may only exist as an accessibility element
            // within a host shared with static text and empty space.
            let screenPoint = window.convert(point, to: window.screen.coordinateSpace)
            if #available(iOS 18.0, *),
               let hit = window.accessibilityHitTest(screenPoint, event: nil) as? NSObject,
               hit.isAccessibilityElement {
                return isActionElement(hit)
            }
            // Older systems: inspect just the touched subtree, not the entire list.
            var budget = 80
            return containsAction(view, at: screenPoint, budget: &budget)
        }

        private func isActionElement(_ element: NSObject) -> Bool {
            let traits = element.accessibilityTraits
            guard !traits.contains(.notEnabled), !element.accessibilityElementsHidden else { return false }
            if traits.contains(.button) || traits.contains(.link) || traits.contains(.adjustable) { return true }
            return element.isAccessibilityElement && element.accessibilityRespondsToUserInteraction
        }

        private func containsAction(_ container: NSObject, at point: CGPoint, budget: inout Int) -> Bool {
            guard budget > 0, !container.accessibilityElementsHidden,
                  !container.accessibilityTraits.contains(.notEnabled) else { return false }
            let count = container.accessibilityElementCount()
            guard count > 0, count != NSNotFound else { return false }
            for index in 0..<min(count, budget) {
                guard budget > 0 else { break }
                budget -= 1
                guard let child = container.accessibilityElement(at: index) as? NSObject,
                      child !== container, child.accessibilityFrame.contains(point) else { continue }
                if isActionElement(child) { return true }
                if !child.isAccessibilityElement, containsAction(child, at: point, budget: &budget) { return true }
            }
            return false
        }

        @objc private func valueChanged(_ sender: UIControl) {
            sender.removeTarget(self, action: #selector(valueChanged(_:)), for: .valueChanged)
            if sender.isEnabled { AppTouchFeedback.perform() }
        }

        @objc private func feedback() {
            AppTouchFeedback.completedTap(startedAt: startedAt, interactive: interactive)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }

    func makeUIView(context: Context) -> Host { Host() }
    func updateUIView(_ uiView: Host, context: Context) {}
}
#endif
