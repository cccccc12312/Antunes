import Combine
import SwiftUI

#if os(iOS)
public struct IOSMainWindow: View {
    @ObservedObject private var decks = DualPlayback.shared
    public init() {}
    public var body: some View { IOSPlaybackWindow(player: decks.focused) }
}

/// 旋转期间沿用旧画面的颜色，待新布局就位后淡出。只保留内存中的临时视图。
private struct InterfaceRotationTransition: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {}

    final class Observer: UIViewController {
        private static weak var previous: UIView?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            guard let window = viewIfLoaded?.window,
                  (view.bounds.width > view.bounds.height) != (size.width > size.height) else { return }
            SettingsManager.shared.cancelPendingSearchFocus()
            Self.previous?.removeFromSuperview()
            guard !UIAccessibility.isReduceMotionEnabled, !window.isHidden,
                  let snapshot = window.snapshotView(afterScreenUpdates: false) else { return }
            snapshot.isUserInteractionEnabled = false
            snapshot.accessibilityElementsHidden = true
            snapshot.frame = window.bounds
            snapshot.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
            window.addSubview(snapshot)
            Self.previous = snapshot
            let registered = coordinator.animate(alongsideTransition: { _ in
                snapshot.center = CGPoint(x: size.width / 2, y: size.height / 2)
                snapshot.alpha = 0
            }, completion: { _ in snapshot.removeFromSuperview() })
            if !registered { snapshot.removeFromSuperview() }
        }
    }
}

private var isIOS16System: Bool {
    if #available(iOS 17.0, *) { return false }
    return true
}

/// 底栏最小化进度单独成模型：滚动拖动每帧变化，只让底栏变换
/// modifier 订阅它。根视图用 @State 持引用（不订阅），避免每帧
/// 整窗（5 个 tab 页面 + 玻璃底栏）重算导致滑动掉帧。
private final class BottomBarMinimizeModel: ObservableObject {
    @Published var progress: CGFloat = 0
    /// smoothstep 缓动后的进度：起步/收尾慢、中段快，
    /// 避免线性映射下底栏收缩生硬、松手吸附跳变。
    var easedProgress: CGFloat {
        let p = min(1, max(0, progress))
        return p * p * (3 - 2 * p)
    }
    // 拖动起点不发布：放根 @State 会在每次拖动开始时整窗更新一次。
    var dragStartProgress: CGFloat?
    var dragStartTranslation: CGFloat = 0
}

/// 整排轻缩（双栏/竖排/实体/Safari dock）。
private struct BottomBarWholeMinimize: ViewModifier {
    @ObservedObject var model: BottomBarMinimizeModel
    let enabled: Bool
    func body(content: Content) -> some View {
        content
            .scaleEffect(enabled ? 1 - 0.18 * model.easedProgress : 1, anchor: .bottom)
            .opacity(enabled ? 1 - 0.08 * model.easedProgress : 1)
    }
}

/// 控制条：缩小保留，横屏平移到屏幕中心，竖屏下移到底栏行。
/// 宽度随进度收缩到内容宽（封面+歌名+四按钮），最小化形态是
/// 居中小胶囊，不再保留展开态的整段宽度。
private struct BottomBarPlayerMinimize: ViewModifier {
    @ObservedObject var model: BottomBarMinimizeModel
    let horizontal: Bool
    let centerShift: CGFloat
    let dropShift: CGFloat
    let expandedWidth: CGFloat
    let minimizedWidth: CGFloat
    func body(content: Content) -> some View {
        // DeepSeek: 始终按 expandedWidth 布局，视觉收缩全走 scaleEffect，
        // 不再每帧改 frame 触发整链 layout 递归（掉帧/没动画主因）。
        let p = model.easedProgress
        let widthRatio: CGFloat = expandedWidth > 0
            ? (expandedWidth + (minimizedWidth - expandedWidth) * p) / expandedWidth
            : 1
        let extra = 1 - 0.12 * p
        return content
            .frame(width: expandedWidth, alignment: .center)
            .scaleEffect(x: widthRatio * extra, y: extra, anchor: .center)
            .offset(x: horizontal ? centerShift * p : 0,
                    y: horizontal ? 0 : dropShift * p)
    }
}

/// 两翼（歌词胶囊/tab）：向中间收缩并完全淡出。玻璃材质在
/// GlassEffectContainer 里不完全跟随 opacity，进度过半后直接
/// hidden 摘掉渲染，避免「词」圆钮残影叠到控制条按钮上。
private struct BottomBarWingsMinimize: ViewModifier {
    @ObservedObject var model: BottomBarMinimizeModel
    let horizontal: Bool
    func body(content: Content) -> some View {
        // DeepSeek: 去掉 minimizeHidden 身份切换（跨阈值销毁重建玻璃），
        // compositingGroup 让玻璃跟随 opacity，提前收零无残影。
        let p = model.easedProgress
        let fade = max(0, 1 - 2.0 * p)
        return content
            .compositingGroup()
            .scaleEffect(x: 1 - 0.7 * p,
                         y: 1 - 0.25 * p, anchor: .center)
            .offset(y: horizontal ? 0 : -24 * p)
            .opacity(fade)
            .allowsHitTesting(p < 0.3)
            .accessibilityHidden(p > 0.3)
    }
}

private extension View {
    @ViewBuilder
    func minimizeHidden(_ isHidden: Bool) -> some View {
        if isHidden { hidden() } else { self }
    }
}

private struct IOSPlaybackWindow: View {
    @ObservedObject var player: PlayerService
    init(player: PlayerService) {
        self.player = player
        if #unavailable(iOS 17.0) {
            let saved = UserDefaults.standard.string(forKey: "startTab") ?? "library"
            _selectedTab = State(initialValue: IOSTab(rawValue: saved) ?? .library)
            _interfaceSize = State(initialValue: UIScreen.main.bounds.size)
        }
    }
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
    /// 滚动时最小化工具栏：0 展开、1 隐藏，拖动中实时跟随手指位移，
    /// 松手按阈值吸附。bottomBarHidden 为吸附后的终态。
    @State private var bottomBarHidden = false
    @State private var bottomBarModel = BottomBarMinimizeModel()
    @GestureState private var bottomBarDragging = false
    /// Safari 底栏模式已有自己的折叠/原生最小化，新拖动在该模式禁用，
    /// 避免双手势叠加与原生 tabBarMinimizeBehavior 冲突。
    private var usesSafariBottomBarMode: Bool {
        !dualBar && !verticalTabBar && !solidTabBar && safariTabBar
    }
    @Namespace private var nowPlayingTransition
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.scenePhase) private var scenePhase

    /// The app's intended scheme, read on this ancestor so the search-active
    /// tab environment can't invert it (#31).
    private var resolvedColorScheme: ColorScheme {
        settings.appearance.colorScheme ?? systemColorScheme
    }

    /// Safari 式最小化吸附：拖动中 progress 直接赋值实时跟手（无隐式动画），
    /// 松手同步 spring 吸附到展开/最小化；clearance 终态延后到视觉动画后
    /// 再更新，避免同事务改 ScrollView inset 吞掉底栏动画。
    private func applyBottomBarSnap(hidden: Bool) {
        let target: CGFloat = hidden ? 1 : 0
        // 已在终态不重复发布，避免切 tab 等场景无谓整树更新。
        guard bottomBarModel.progress != target || bottomBarHidden != hidden else { return }
        if bottomBarModel.progress != target {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                bottomBarModel.progress = target
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if (bottomBarModel.progress > 0.5) == hidden, bottomBarHidden != hidden {
                bottomBarHidden = hidden
            }
        }
    }

    private func snapBottomBar(hidden: Bool, afterGesture: Bool = false) {
        applyBottomBarSnap(hidden: hidden)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceTabMotion
    @State private var departingTab: IOSTab?
    @State private var slideRevision = 0
    @State private var selectedTab: IOSTab = .home
    @AppStorage("bottomBarIconWeight") private var bottomBarIconWeight = "thin"
    @AppStorage("bottomBarLyrics") private var lyricsOpen = true
    @AppStorage("safariTabBar") private var safariTabBar = false
    @AppStorage("verticalTabBar") private var verticalTabBar = false
    @AppStorage("solidTabBar") private var solidTabBar = false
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
    @State private var pendingPlaylistPushTask: Task<Void, Never>?
    @State private var pendingDestination: Destination?
    @State private var lastCommittedDestination: Destination?
    @State private var lastCommittedAt: Date = .distantPast
    @State private var ios16ColdStartSettled = false
    @State private var startupTabApplied = false
    /// 歌词胶囊拖动 seek：拖动中的目标进度百分比（nil = 没在拖）。
    /// 填充层读它跟手，松手 seek 后清掉、回到播放时钟。
    @State private var lyricScrubFraction: Double?
    /// 拖动 seek 松手的时刻。紧跟着的那次抬手可能被点按手势认成
    /// 「点歌词条收起板块」，用它把那一下吞掉（与迷你条横滑同款处理）。
    @State private var lyricScrubEndedAt: Date?
    /// 上一次界面是否横屏（横屏自动全屏只在方向变化边沿触发，
    /// 横屏里手动关掉全屏不会立刻又被打开）。
    @State private var wasLandscape = false
    /// 当前全屏播放页是不是横屏自动打开的（只有它才在转回竖屏时自动关，
    /// 手动打开的不受影响）。
    @State private var nowPlayingAutoOpened = false

    var body: some View {
        gatedBody
            .onChange(of: interfaceSize) { size in
                let landscape = size.width > size.height && size.width >= 500
                defer { wasLandscape = landscape }
                guard settings.landscapeAutoNowPlaying, landscape != wasLandscape else { return }
                if landscape {
                    // 任意页面都可触发（子页面/设置页同理），无曲目不打开。
                    guard player.currentTrack != nil, !player.showNowPlaying else { return }
                    nowPlayingAutoOpened = true
                    player.showNowPlaying = true
                } else if nowPlayingAutoOpened {
                    nowPlayingAutoOpened = false
                    player.showNowPlaying = false
                }
            }
            .onChange(of: player.showNowPlaying) { shown in
                // 横屏里手动关掉：清标记，等下一次方向变化再触发。
                if !shown { nowPlayingAutoOpened = false }
            }
            .onChange(of: settings.landscapeAutoNowPlaying) { on in
                // 已在横屏时打开开关立即触发，不等下一次旋转。
                guard on, wasLandscape, player.currentTrack != nil,
                      !player.showNowPlaying else { return }
                nowPlayingAutoOpened = true
                player.showNowPlaying = true
            }
            .onChange(of: dualBar) { DualPlayback.shared.configure($0) }
            .onChange(of: ObjectIdentifier(player)) { _ in
                artworkStore.follow(player)
                player.startsWithCurrentOfficial = followsCurrentOfficial
            }
            .background(TouchFeedbackHost())
            .background(InterfaceRotationTransition().allowsHitTesting(false))
            .modifier(FavoriteDestinationPresenter(enabled: !player.showNowPlaying))
            .tint(Theme.accent)
            .modifier(AppToggleStyleModifier())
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
            .modifier(AppToggleStyleModifier())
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
                if isIOS16System && !ios16ColdStartSettled {
                    DispatchQueue.main.async {
                        ios16ColdStartSettled = true
                    }
                }
            }
            .onChange(of: followsCurrentOfficial) { value in
                if !usesIPadSidebar { player.startsWithCurrentOfficial = value }
            }
            .onChange(of: selectedTab) { tab in
                if tab != .search {
                    previousTab = tab
                } else if startupTabApplied {
                    settings.requestSearchKeyboardFocus()
                }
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
                DailyRefreshCoordinator.shared.updateScenePhase(scenePhase)
            }
            .task(id: scenePhase == .active ? account.offlineScope : nil) {
                guard scenePhase == .active, let scope = account.offlineScope, scope != "guest" else { return }
                while !Task.isCancelled {
                    await account.refreshActiveNickname()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .onChange(of: scenePhase) { phase in
                DailyRefreshCoordinator.shared.updateScenePhase(phase)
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
                .modifier(AppToggleStyleModifier())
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

    // 壁纸要铺到各个板块页，所以 @AppStorage 提到这一层（page() 在这里铺底色）
    @AppStorage("libraryGlass") private var libraryGlassOn = false
    @AppStorage("libraryWallpaper") private var libraryWallpaper = Data()
    @AppStorage("libraryWallpaperLandscape") private var libraryWallpaperLandscape = Data()
    @AppStorage("libraryWallpaperAllTabs") private var libraryWallpaperAllTabs = true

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
            } else if #available(iOS 17.0, *) {
                // 旧系统全屏 cover 拖动时可能移除下层主页。让主页一直留在原位，
                // 只移动独立覆盖层，按完整窗口高度退出，避免改变底层布局；
                // 避免内层 GeometryReader 随状态变化重复布局，并使用轻快弹簧减少进出卡顿。
                let travelHeight = max(UIScreen.main.bounds.height, UIScreen.main.bounds.width)
                ZStack {
                    appContent
                        .allowsHitTesting(!player.showNowPlaying)
                        .accessibilityHidden(player.showNowPlaying)
                    ZStack {
                        if player.showNowPlaying {
                            nowPlayingPresentation(usesSystemInteractiveDismissal: false)
                                .environment(\.colorScheme, .dark)
                                .transition(reduceTabMotion ? .opacity : .offset(y: travelHeight))
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .animation(reduceTabMotion ? nil : .spring(response: 0.36, dampingFraction: 0.92),
                               value: player.showNowPlaying)
                    .allowsHitTesting(player.showNowPlaying)
                }
            } else {
                // iOS 16 专用隔离方案：用显式 offset + 受控挂载替代条件 `.transition(.offset(y:))`，
                // 避免 iOS 16 上条件转场中途停滞或复用未清零的拖动偏移导致后续打开卡在半屏。
                let travelHeight = max(UIScreen.main.bounds.height, UIScreen.main.bounds.width)
                ZStack {
                    appContent
                        .allowsHitTesting(!player.showNowPlaying)
                        .accessibilityHidden(player.showNowPlaying)
                    IOS16NowPlayingOverlay(
                        isPresented: player.showNowPlaying,
                        reduceMotion: reduceTabMotion,
                        travelHeight: travelHeight
                    ) {
                        nowPlayingPresentation(usesSystemInteractiveDismissal: false)
                            .tint(Theme.accent)
                            .environment(\.dynamicTypeSize, settings.uiDynamicTypeSize)
                            .environment(\.colorScheme, .dark)
                    }
                    .ignoresSafeArea()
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
        // 全版本不透明兜底：18–25 透明会露窗口黑、iOS 17 会卡布局循环
        // （#213）；iOS 26 透明则 zoom 转场露下层页重影、下滑退出卡顿。
        if #available(iOS 16.4, *) {
            // iOS 26 原用 .clear：zoom 转场中透明盖层露出下层主页与歌词
            // 叠成重影，下滑退出时系统还要实时渲染下层整页导致卡顿。
            // 改与 18–25 一致的不透明兜底底色，下层页不参与转场渲染。
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
                .presentationBackground(nowPlayingCoverBackdrop)
        } else {
            nowPlayingPresentation(usesSystemInteractiveDismissal: usesSystemInteractiveDismissal)
        }
    }

    /// 播放页盖层的不透明兜底底色，取主界面同色。
    ///
    /// 旧系统的播放页可能使用深色环境，盖层底色单独按应用外观解析。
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
        UIDevice.current.userInterfaceIdiom == .pad && showsBottomNavigation && !verticalTabBar && !dualBar && !solidTabBar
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
            .environment(\.openDestination, openDestination)
        }
        .background(InterfaceRotationTransition().allowsHitTesting(false))
        .modifier(NowPlayingLoginPresenter())
        .modifier(PlayerScreenAwake(player: player, settings: settings))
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
            if !dualBar, !verticalTabBar, !solidTabBar, safariTabBar, #available(iOS 26.0, *) {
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
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .updating($bottomBarDragging) { _, state, _ in if !state { state = true } }
                .onChanged { value in
                    guard !usesSafariBottomBarMode, player.miniPlayerTrack != nil else { return }
                    if bottomBarModel.dragStartProgress == nil {
                        bottomBarModel.dragStartProgress = bottomBarModel.progress
                        bottomBarModel.dragStartTranslation = value.translation.height
                    }
                    guard abs(value.translation.height) > abs(value.translation.width) * 1.2 else { return }
                    // 上滑实时收缩，下滑实时展开，100pt 位移走满程；
                    // 用相对起点位移，先横后纵不跳变。
                    let dy = value.translation.height - bottomBarModel.dragStartTranslation
                    let start = bottomBarModel.dragStartProgress ?? bottomBarModel.progress
                    // 量化到约 0.5pt 步进并跳过相同值，减少发布次数。
                    let raw = min(1, max(0, start - dy / 100))
                    let next = (raw * 240).rounded() / 240
                    guard next != bottomBarModel.progress else { return }
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { bottomBarModel.progress = next }
                }
                .onEnded { value in
                    bottomBarModel.dragStartProgress = nil
                    guard !usesSafariBottomBarMode else { return }
                    let dy = value.translation.height
                    guard abs(dy) > abs(value.translation.width) * 1.5 else {
                        snapBottomBar(hidden: bottomBarHidden, afterGesture: true)
                        return
                    }
                    // 松手吸附：过半或甩动方向决定终态。
                    let predicted = value.predictedEndTranslation.height
                    let hide = bottomBarModel.progress > 0.5 || predicted < -160
                    snapBottomBar(hidden: hide && predicted < 160, afterGesture: true)
                }
        )
        .onChange(of: selectedTab) { _ in snapBottomBar(hidden: false) }
        .onChange(of: bottomBarDragging) { dragging in
            // 延后检查避免与 onEnded 抢跑反转目标取消动画：
            // onEnded 已执行则起点已清不重复 snap；手势被取消才兜底。
            guard !dragging else { return }
            DispatchQueue.main.async {
                guard bottomBarModel.dragStartProgress != nil else { return }
                bottomBarModel.dragStartProgress = nil
                applyBottomBarSnap(hidden: bottomBarModel.progress > 0.5)
            }
        }
        // 曲目结束/底栏组成变化时重置隐藏，避免无底栏可恢复的残留状态。
        .onChange(of: player.miniPlayerTrack?.id) { id in
            if id == nil { snapBottomBar(hidden: false) }
        }
        .onChange(of: lyricsOpen) { _ in snapBottomBar(hidden: false) }
        .onChange(of: safariTabBar) { _ in snapBottomBar(hidden: false) }
        .onChange(of: customGlass) { _ in snapBottomBar(hidden: false) }
        .onChange(of: dualBar) { _ in snapBottomBar(hidden: false) }
        .onChange(of: verticalTabBar) { _ in snapBottomBar(hidden: false) }
        .onChange(of: solidTabBar) { _ in snapBottomBar(hidden: false) }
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
                    .toolbarVisibility(customGlass || bottomBarHidden ? .hidden : .automatic, for: .tabBar)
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
        .background {
            IOS26SafariTabBarSync(colorScheme: resolvedColorScheme)
                .allowsHitTesting(false)
        }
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
                        .modifier(BottomBarWholeMinimize(model: bottomBarModel, enabled: true))
                        .frame(maxWidth: .infinity)
                        .modifier(IOS26DockColorSync(colorScheme: resolvedColorScheme))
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
            let landscapeBreathing: CGFloat = 8
            let fullClearance: CGFloat = {
                if isReadingConversation { return 0 }
                if dualBar { return isLandscape && size.width >= 600 ? 84 : 147 } // 横屏单排56+底距20+呼吸8；竖屏双排119+20+8
                if solidTabBar {
                    guard hasTrack || showsBottomNavigation else {
                        return Theme.Layout.scrollBreathingMargin
                    }
                    if isLandscape {
                        return SolidBottomDock.landscapeHeight + landscapeBottomInset + landscapeBreathing
                    }
                    let tabsH: CGFloat = showsBottomNavigation ? (showsTabBarLabels ? 52 : 48) : 0
                    let miniH: CGFloat = hasTrack ? (SolidBottomDock.miniHeight + (showsBottomNavigation ? 12 : 16)) : 0
                    return tabsH + miniH + 12
                }
                guard verticalTabBar || hasTrack || showsBottomBar else {
                    return Theme.Layout.scrollBreathingMargin
                }
                if isLandscape {
                    // 横屏底栏距屏幕底 landscapeBottomInset(20)，clearance
                    // 必须把这段算进去，否则内容最后一行被底栏压住 12pt。
                    return chromeHeight + landscapeBottomInset + landscapeBreathing
                }
                return chromeHeight + (verticalTabBar ? 0 : bottomOffset) + Theme.Layout.FloatingChrome.extraPadding
            }()
            // clearance 只跟吸附终态走，不随拖动每帧插值：环境值每帧变化
            // 会让所有页面整树重布局，滚动中表现为内容跳/卡。吸附时与
            // 底栏同一动画补位一次即可。私聊页 fullClearance=0 不反向生长。
            // clearance 恒定不随最小化变化：环境值变化会让所有页面
            // 重布局并修正滚动偏移，滚动中表现为跳/卡。最小化后底部
            // 多留一点呼吸空间无妨。
            let clearance = fullClearance

            ZStack {
                // 最底层永远是当前板块的底色：即使某一帧所有页面都被 opacity 置 0
                // （见 `renderedTabs` 的注释），露出的也是页面同色而不是窗口白。
                Color.clear
                    .background(pageBackground(activeTab))
                if settings.showHome {
                    page(.home, width: size.width) { tabStack(.home) { HomeView() } }
                }
                if settings.showExplore {
                    page(.explore, width: size.width) { tabStack(.explore) { ExploreView() } }
                }
                if settings.showFM {
                    page(.fm, width: size.width) { tabStack(.fm) { FMView() } }
                }
                if settings.showSearch {
                    page(.search, width: size.width) { tabStack(.search) { SearchView(query: "") } }
                }
                page(.library, width: size.width) { tabStack(.library) { IOSLibraryView(showLogin: $showLogin) } }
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
                    // iOS 26.x 竖屏下 TabView 隐藏底栏后仍保留 34pt 底部安全区，
                    // 内层 ignoresSafeArea 不会把定高 VerticalBottomDock 压到底部，
                    // 传 landscapeBottomInset(20) 会叠加成 54pt 偏高；仅对 26.x 竖屏
                    // 改用与常规底栏一致的 bottomOffset(-14)，落回距底 20pt，不触碰 iOS 27+。
                    let isIOS26Portrait = !isLandscape
                        && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
                    let verticalBottomPadding = isIOS26Portrait ? bottomOffset : landscapeBottomInset
                    VerticalBottomDock(items: visibleTabItems, selection: tabSelection,
                                       onReselect: { popToRoot($0) }, transitionNamespace: nowPlayingTransition,
                                       bottomPadding: verticalBottomPadding, size: size, dual: dualBar)
                        .ignoresSafeArea(.container, edges: isIOS26Portrait ? [] : .bottom)
                } else if !isReadingConversation && solidTabBar {
                    SolidBottomDock(items: visibleTabItems, selection: tabSelection,
                                    showsNavigation: showsBottomNavigation, isLandscape: isLandscape,
                                    onReselect: { popToRoot($0) }, transitionNamespace: nowPlayingTransition)
                } else if !isReadingConversation {
                layout {
                    if hasTrack {
                        IOSMiniPlayerBar(presentation: .legacyOverlay,
                                         overlayHeight: horizontal || playerOnly ? barHeight : nil,
                                         morphNamespace: horizontal ? barGlass : nil)
                            .nowPlayingTransitionSource(in: nowPlayingTransition)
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
                            // 控制条居中保留：最小化时缩小成居中小胶囊不消失。
                            // 横屏从左侧平移到屏幕中心；竖屏下移到原底栏行位置。
                            .modifier(BottomBarPlayerMinimize(
                                model: bottomBarModel,
                                horizontal: horizontal,
                                centerShift: max(0, size.width / 2
                                    - min(horizontal ? playerWidth : size.width - sideInset * 2,
                                          settings.miniPlayerTrackButtonsEnabled ? 348 : 264) / 2
                                    - sideInset),
                                dropShift: barHeight + Theme.Layout.FloatingChrome.barSpacing,
                                expandedWidth: horizontal ? playerWidth : size.width - sideInset * 2,
                                minimizedWidth: min(horizontal ? playerWidth : size.width - sideInset * 2,
                                                    settings.miniPlayerTrackButtonsEnabled ? 348 : 264)))
                            .zIndex(1)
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
                        // 两翼（歌词胶囊左/tab右）向中间控制条收缩淡出。
                        .modifier(BottomBarWingsMinimize(model: bottomBarModel, horizontal: horizontal))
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
                // 滚动时最小化：收缩成居中小胶囊保留，不完全隐藏。
                // 常规底栏的部件级变换在上面；双栏/竖排/实体底栏整排轻缩。
                .modifier(BottomBarWholeMinimize(
                    model: bottomBarModel,
                    enabled: dualBar || verticalTabBar || solidTabBar))
                .modifier(IOS26DockColorSync(colorScheme: resolvedColorScheme))
                .animation(
                    isIOS16System
                        ? (ios16ColdStartSettled && size.width > 0 && player.activeQishuiScene == nil ? AppAnimation.standard : nil)
                        : nil,
                    value: player.miniPlayerTrack != nil
                )
                // 键盘可覆盖两条底栏，但不改变它们的位置或横竖布局。
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .ignoresSafeArea(.container, edges: isLandscape ? .bottom : [])
            }
            // 整屏底色：横屏左右两条安全区（刘海/圆角那两块）露的是窗口色，
            // 铺一层当前 tab 的底色并 ignore 安全区，才能和页面里一致。
            .background(pageBackground(activeTab).ignoresSafeArea())
        }
        .animation(!isIOS16System && player.activeQishuiScene == nil ? AppAnimation.standard : nil, value: player.miniPlayerTrack != nil)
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
                    LyricProgressFill(clock: player.clock, duration: player.duration,
                                      overrideFraction: lyricScrubFraction)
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
                // 拖动 seek 的时间预览：贴在胶囊内顶部，不挡歌词主体，
                // 也不会被胶囊外的裁剪吃掉。
                .overlay(alignment: .top) {
                    if let fraction = lyricScrubFraction, player.duration > 0 {
                        Text("\(Formatters.duration(fraction * player.duration)) / \(Formatters.duration(player.duration))")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.black.opacity(0.55)))
                            .padding(.top, 3)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                // 展开态横向拖动 = 按手指位置百分比 seek（松手才真正跳）；
                // 折叠「词」圆钮不参与，仍是点按展开。minimumDistance 让
                // 原有点按（收起板块）照常工作，拖过阈值后点按再用
                // lyricScrubEndedAt 吞掉松手那一下，双保险。
                .simultaneousGesture(lyricScrubGesture(width: lyricWidth, folded: folded))
                // 仅在板块展开时点歌词条才收起板块；歌词已展开时不触发状态变更。
                // 胶囊不做点按进全屏（用户明确），全屏入口是控制条封面。
                .onTapGesture {
                    if let t = lyricScrubEndedAt, Date().timeIntervalSince(t) < 0.6 { return }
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

    /// 歌词胶囊拖动 seek：手指在胶囊内的横向位置百分比即目标进度
    /// （和进度条一致的绝对定位），填充跟手、顶部显示时间预览，
    /// 松手才 `seek`。纵向为主的拖动不接管，免得和页面滚动/展开打架；
    /// FM 漫游没有可跳的单曲进度，同样不接管。
    private func lyricScrubGesture(width: CGFloat, folded: Bool) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .onChanged { value in
                guard !folded, player.miniPlayerTrack != nil,
                      player.duration > 0, !player.isFMMode, width > 1 else { return }
                if lyricScrubFraction == nil {
                    // 起手先判方向：横向占优才进入拖动 seek。
                    guard abs(value.translation.width) >= abs(value.translation.height) else { return }
                    player.isScrubbing = true
                }
                lyricScrubFraction = min(1, max(0, Double(value.location.x / width)))
            }
            .onEnded { _ in
                guard let fraction = lyricScrubFraction else { return }
                lyricScrubFraction = nil
                player.isScrubbing = false
                lyricScrubEndedAt = Date()
                guard player.duration > 0 else { return }
                AppTouchFeedback.perform()
                player.seek(to: fraction * player.duration)
            }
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
        let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
        let fallbackIconColor: Color = isIOS26
            ? IOS26DockPalette.secondaryForeground(for: resolvedColorScheme)
            : .secondary
        return Button {
            setExpanded(true)
        } label: {
            ZStack {
                Circle().fill(.clear)
                if let only = singleTabIcon {
                    (only == "dot.radiowaves.right" ? Image(uiImage: GlassTabBar.radioImage) : Image(systemName: only))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(fallbackIconColor)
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
                        .foregroundStyle(fallbackIconColor)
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
        DispatchQueue.main.async { startupTabApplied = true }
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
        settings.requestSearchKeyboardFocus()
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
        let currentTop: Destination? = usesIPadSidebar ? iPadPath.last : binding(for: activeTab).wrappedValue.last
        // 连点保护：当前已在目标页、正在预加载同一目标、或刚提交过同一目标，直接忽略重复点击。
        if currentTop == destination { return }
        if pendingPlaylistPushTask != nil && pendingDestination == destination { return }
        if lastCommittedDestination == destination && Date().timeIntervalSince(lastCommittedAt) < 0.8 { return }

        let commit: () -> Void = {
            lastCommittedDestination = destination
            lastCommittedAt = Date()
            if usesIPadSidebar {
                iPadPath.appendIfNotCurrent(destination)
                return
            }
            let path = binding(for: activeTab)
            var destinations = path.wrappedValue
            destinations.appendIfNotCurrent(destination)
            path.wrappedValue = destinations
        }
        if case .album(let albumID) = destination {
            if AlbumDetailMemoryCache.shared.cached(id: albumID) != nil {
                pendingPlaylistPushTask?.cancel()
                pendingPlaylistPushTask = nil
                pendingDestination = nil
                PreloadingDestinationStore.shared.clear()
                commit()
                return
            }
            let originTab = activeTab
            pendingPlaylistPushTask?.cancel()
            pendingDestination = destination
            PreloadingDestinationStore.shared.begin(destination)
            pendingPlaylistPushTask = Task { @MainActor in
                await Self.preloadAlbum(id: albumID)
                guard !Task.isCancelled else { return }
                await PreloadingDestinationStore.shared.waitForCurrentCyclePeak(ifMatching: destination)
                guard !Task.isCancelled else { return }
                pendingPlaylistPushTask = nil
                pendingDestination = nil
                PreloadingDestinationStore.shared.clear(ifMatching: destination)
                guard activeTab == originTab || usesIPadSidebar else { return }
                commit()
            }
            return
        }
        guard let target = Self.playlistPreloadTarget(for: destination),
              let accountScope = account.offlineScope else {
            pendingPlaylistPushTask?.cancel()
            pendingPlaylistPushTask = nil
            pendingDestination = nil
            PreloadingDestinationStore.shared.clear()
            commit()
            return
        }
        let storageScope = PlaylistContent.resolvedStorageScope(
            accountScope: accountScope,
            sourcePlatform: target.platform,
            savedOwnerScope: target.otherOwner.map { "saved:\($0.platform.rawValue):\($0.accountID)" }
        )
        if PlaylistSnapshotStore.shared.cachedSnapshot(id: target.id, scope: storageScope) != nil {
            pendingPlaylistPushTask?.cancel()
            pendingPlaylistPushTask = nil
            pendingDestination = nil
            PreloadingDestinationStore.shared.clear()
            commit()
            return
        }
        let originTab = activeTab
        pendingPlaylistPushTask?.cancel()
        pendingDestination = destination
        PreloadingDestinationStore.shared.begin(destination)
        pendingPlaylistPushTask = Task { @MainActor in
            await Self.preloadPlaylistSnapshot(target: target, storageScope: storageScope)
            guard !Task.isCancelled else { return }
            await PreloadingDestinationStore.shared.waitForCurrentCyclePeak(ifMatching: destination)
            guard !Task.isCancelled else { return }
            pendingPlaylistPushTask = nil
            pendingDestination = nil
            PreloadingDestinationStore.shared.clear(ifMatching: destination)
            guard activeTab == originTab || usesIPadSidebar else { return }
            commit()
        }
    }

    @ViewBuilder
    private func tabStack<Content: View>(
        _ tab: IOSTab,
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        let path = binding(for: tab)
        let isTabSwitching = departingTab != nil
        let showsWallpaper = libraryGlassOn && (libraryWallpaperAllTabs || tab == .library)
        NavigationStack(path: path) {
            content()
                .modifier(IOS16LargeTitleRootModifier())
                .modifier(IOS16TransparentWallpaperNavBarModifier(enabled: showsWallpaper))
                .appDestinations()
                .background {
                    // 在导航栈内把壁纸放在不透明底色上，否则底色会盖住壁纸。
                    ZStack {
                        pageBackground(tab)
                        if showsWallpaper {
                            // 仅在切换 Tab 时抵消 tabViewport 平移；同一 Tab 内进入/退出歌单（push/pop）
                            // 时保持 offset 为 0，避免把壁纸推离左侧露出白条。
                            GeometryReader { geo in
                                let counterX: CGFloat = (isTabSwitching && path.wrappedValue.isEmpty)
                                    ? -geo.frame(in: .named("tabViewport")).minX
                                    : 0
                                LibraryWallpaperBackground(
                                    portrait: libraryWallpaper, landscape: libraryWallpaperLandscape,
                                    enabled: true
                                )
                                .offset(x: counterX)
                                .transaction { $0.animation = nil }
                            }
                            .clipped()
                            .allowsHitTesting(false)
                        }
                    }
                    .ignoresSafeArea()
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
            .animation(
                reduceTabMotion || (isIOS16System && !ios16ColdStartSettled)
                    ? nil
                    : .timingCurve(0.32, 0.72, 0, 1, duration: 0.38),
                value: activeTab
            )
            .opacity(activeTab == tab || departingTab == tab ? 1 : 0)
            .allowsHitTesting(activeTab == tab)
            .accessibilityHidden(activeTab != tab)
            .transformPreference(CoverFlowSurfacePreference.self) {
                if activeTab != tab { $0 = false }
            }
            .zIndex(activeTab == tab ? 1 : 0)
    }

    private func binding(for tab: IOSTab) -> Binding<[Destination]> {
        let raw: Binding<[Destination]>
        switch tab {
        case .home: raw = $homePath
        case .explore: raw = $explorePath
        case .fm: raw = $fmPath
        case .search: raw = $searchPath
        case .library: raw = $libraryPath
        }
        return Binding(
            get: { raw.wrappedValue },
            set: { newValue in
                // 防止 NavigationLink 在主页加载期被连点时连续 push 两个相同页面。
                var deduped: [Destination] = []
                deduped.reserveCapacity(newValue.count)
                for item in newValue where deduped.last != item {
                    deduped.append(item)
                }
                raw.wrappedValue = deduped
            }
        )
    }

    private struct PlaylistPreloadTarget {
        let id: Int
        let platform: MusicPlatform?
        let otherOwner: OtherAccountPlaylist?
    }

    private static func playlistPreloadTarget(for destination: Destination) -> PlaylistPreloadTarget? {
        switch destination {
        case .playlist(let id), .createdPlaylist(let id), .chartPlaylist(let id), .radarPlaylist(let id):
            return PlaylistPreloadTarget(id: id, platform: nil, otherOwner: nil)
        case .recommendedPlaylist(let id, let platform, _, _):
            return PlaylistPreloadTarget(id: id, platform: platform, otherOwner: nil)
        case .otherCreatedPlaylist(let entry):
            return PlaylistPreloadTarget(id: entry.playlist.id, platform: entry.platform, otherOwner: entry)
        default:
            return nil
        }
    }

    private static func preloadPlaylistSnapshot(target: PlaylistPreloadTarget, storageScope: String) async {
        // 先查本地磁盘快照（微秒~毫秒级）。
        if let disk = await PlaylistSnapshotStore.shared.load(id: target.id, scope: storageScope) {
            if let cover = disk.detail.coverImgUrl?.resizedImageURL(960),
               ImageCache.shared.memoryImageOrVariant(for: cover) == nil {
                _ = await ImageCache.shared.image(for: cover)
            }
            return
        }
        // 磁盘未命中：留在当前主页短暂等待网络返回歌单详情 + 封面（最长 1.5s，防止弱网卡死）。
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                let response: MusicAPI.PlaylistDetailResponse?
                if let other = target.otherOwner {
                    response = try? await other.detail()
                } else {
                    response = try? await MusicAPI.playlistDetail(id: target.id, sourcePlatform: target.platform)
                }
                guard let response, !Task.isCancelled else { return }
                let privileges = Dictionary(uniqueKeysWithValues: (response.privileges ?? []).map { ($0.id, $0) })
                let snapshot = PlaylistSnapshot(detail: response.playlist, privileges: privileges)
                PlaylistSnapshotStore.shared.seedMemory(snapshot, scope: storageScope)
                if let cover = response.playlist.coverImgUrl?.resizedImageURL(960),
                   ImageCache.shared.memoryImageOrVariant(for: cover) == nil {
                    _ = await ImageCache.shared.image(for: cover)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(1500))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private static func preloadAlbum(id: Int) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                guard let response = try? await MusicAPI.album(id: id), !Task.isCancelled else { return }
                AlbumDetailMemoryCache.shared.store(response, for: id)
                if let cover = response.album.picUrl?.resizedImageURL(960),
                   ImageCache.shared.memoryImageOrVariant(for: cover) == nil {
                    _ = await ImageCache.shared.image(for: cover)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(1500))
            }
            _ = await group.next()
            group.cancelAll()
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

/// 仅针对 iOS 26.x Safari 底栏：将原生 TabView 的 UITabBar（及其独立圆钮）
/// 同步锁定为与板块/歌词/竖式底栏一致的主题颜色与透明度；iOS 27+ 完全不介入。
private struct IOS26SafariTabBarSync: UIViewRepresentable {
    let colorScheme: ColorScheme

    private static let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26

    func makeUIView(context: Context) -> SyncView {
        let view = SyncView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.isDark = colorScheme == .dark
        return view
    }

    func updateUIView(_ uiView: SyncView, context: Context) {
        guard Self.isIOS26 else { return }
        uiView.isDark = colorScheme == .dark
        uiView.applyToTabBar()
    }

    final class SyncView: UIView {
        var isDark = false
        private weak var syncedTabBar: UITabBar?
        private var boundsObserver: NSKeyValueObservation?
        private static let backingTag = 26_09_26

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard IOS26SafariTabBarSync.isIOS26 else { return }
            applyToTabBar()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard IOS26SafariTabBarSync.isIOS26 else { return }
            applyToTabBar()
        }

        func applyToTabBar() {
            guard IOS26SafariTabBarSync.isIOS26 else { return }
            guard let tabBar = findTabBar() else { return }
            if syncedTabBar !== tabBar {
                syncedTabBar = tabBar
                boundsObserver = tabBar.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.syncPlatterBackings() }
                }
            }
            let style: UIUserInterfaceStyle = isDark ? .dark : .light
            if tabBar.overrideUserInterfaceStyle != style {
                tabBar.overrideUserInterfaceStyle = style
            }
            tabBar.unselectedItemTintColor = IOS26DockPalette.uiPrimaryForeground(isDark: isDark)
            syncPlatterBackings()
        }

        private func findTabBar() -> UITabBar? {
            var responder: UIResponder? = self
            while let current = responder {
                if let tbc = current as? UITabBarController {
                    return tbc.tabBar
                }
                responder = current.next
            }
            return nil
        }

        private func syncPlatterBackings() {
            guard let tabBar = syncedTabBar else { return }
            let color = IOS26DockPalette.uiBackingColor(isDark: isDark)
            var foundPlatter = false
            func walk(_ v: UIView, depth: Int) {
                guard depth <= 4, !v.isHidden, v.alpha > 0.01, v.tag != Self.backingTag else { return }
                let cls = String(describing: type(of: v)).lowercased()
                let isPlatter = depth > 0
                    && v.bounds.height >= 40 && v.bounds.height <= 74
                    && v.bounds.width >= 40
                    && (v.layer.cornerRadius >= 18 || cls.contains("platter") || cls.contains("glass"))
                if isPlatter {
                    foundPlatter = true
                    let backing: UIView
                    if let existing = v.subviews.first(where: { $0.tag == Self.backingTag }) {
                        backing = existing
                    } else {
                        let b = UIView()
                        b.tag = Self.backingTag
                        b.isUserInteractionEnabled = false
                        b.clipsToBounds = true
                        b.layer.cornerCurve = .continuous
                        v.insertSubview(b, at: 0)
                        backing = b
                    }
                    backing.frame = v.bounds
                    backing.layer.cornerRadius = v.layer.cornerRadius > 0 ? v.layer.cornerRadius : v.bounds.height / 2
                    backing.backgroundColor = color
                    return
                }
                for sub in v.subviews { walk(sub, depth: depth + 1) }
            }
            walk(tabBar, depth: 0)
            if !foundPlatter {
                DispatchQueue.main.async { [weak self] in
                    self?.syncPlatterBackingsOnceAfterLayout()
                }
            }
        }

        private func syncPlatterBackingsOnceAfterLayout() {
            guard let tabBar = syncedTabBar else { return }
            let color = IOS26DockPalette.uiBackingColor(isDark: isDark)
            func walk(_ v: UIView, depth: Int) {
                guard depth <= 4, !v.isHidden, v.alpha > 0.01, v.tag != Self.backingTag else { return }
                let cls = String(describing: type(of: v)).lowercased()
                let isPlatter = depth > 0
                    && v.bounds.height >= 40 && v.bounds.height <= 74
                    && v.bounds.width >= 40
                    && (v.layer.cornerRadius >= 18 || cls.contains("platter") || cls.contains("glass"))
                if isPlatter {
                    let backing: UIView
                    if let existing = v.subviews.first(where: { $0.tag == Self.backingTag }) {
                        backing = existing
                    } else {
                        let b = UIView()
                        b.tag = Self.backingTag
                        b.isUserInteractionEnabled = false
                        b.clipsToBounds = true
                        b.layer.cornerCurve = .continuous
                        v.insertSubview(b, at: 0)
                        backing = b
                    }
                    backing.frame = v.bounds
                    backing.layer.cornerRadius = v.layer.cornerRadius > 0 ? v.layer.cornerRadius : v.bounds.height / 2
                    backing.backgroundColor = color
                    return
                }
                for sub in v.subviews { walk(sub, depth: depth + 1) }
            }
            walk(tabBar, depth: 0)
        }
    }
}

/// 仅针对 iOS 26.x：把底栏与迷你播放控制器统一到同一个深浅色环境，
/// 避免两片相邻玻璃在同模式下出现一深一浅；不影响全局其他玻璃，也不触碰 iOS 27+。
private struct IOS26DockColorSync: ViewModifier {
    let colorScheme: ColorScheme

    private static let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26

    func body(content: Content) -> some View {
        if Self.isIOS26 {
            content
                .environment(\.colorScheme, colorScheme)
                .environment(\.ios26DockLockedColorScheme, colorScheme)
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

private struct PlayerScreenAwake: ViewModifier {
    @ObservedObject var player: PlayerService
    @ObservedObject var settings: SettingsManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var ownsIdleTimer = false

    func body(content: Content) -> some View {
        let enabled = settings.keepPlayerScreenOn && player.showNowPlaying && player.isPlaying && scenePhase == .active
        return content
            .onAppear { update(enabled) }
            .onChange(of: enabled) { update($0) }
            .onDisappear { update(false) }
    }

    private func update(_ enabled: Bool) {
        guard enabled != ownsIdleTimer else { return }
        if enabled && UIApplication.shared.isIdleTimerDisabled { return }
        UIApplication.shared.isIdleTimerDisabled = enabled
        ownsIdleTimer = enabled
    }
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

// MARK: - 实体底栏（非悬浮）

private struct SolidBottomDock: View {
    static let miniHeight: CGFloat = 52
    static let landscapeHeight: CGFloat = 60

    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    let showsNavigation: Bool
    let isLandscape: Bool
    let onReselect: (IOSTab) -> Void
    let transitionNamespace: Namespace.ID

    @EnvironmentObject private var player: PlayerService
    @AppStorage("tabBarShowsLabels") private var showsLabels = false
    @Environment(\.colorScheme) private var colorScheme

    private var hasTrack: Bool { player.miniPlayerTrack != nil }

    var body: some View {
        if hasTrack || showsNavigation {
            Group {
                if isLandscape {
                    HStack(spacing: 12) {
                        if hasTrack {
                            miniPlayer
                                .frame(maxWidth: showsNavigation ? 360 : .infinity)
                        }
                        if showsNavigation {
                            tabRow(height: 48)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                } else {
                    VStack(spacing: 0) {
                        if hasTrack {
                            miniPlayer
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                                .padding(.bottom, showsNavigation ? 4 : 8)
                        }
                        if showsNavigation {
                            tabRow(height: showsLabels ? 52 : 48)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(alignment: .top) {
                ZStack(alignment: .top) {
                    (colorScheme == .dark
                        ? Color(uiColor: .secondarySystemGroupedBackground)
                        : Color(uiColor: .systemBackground))
                        .ignoresSafeArea(.container, edges: .bottom)
                    Color(uiColor: .separator)
                        .opacity(colorScheme == .dark ? 0.55 : 0.35)
                        .frame(height: 0.5)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.05), radius: 8, y: -2)
            }
        }
    }

    private var miniPlayer: some View {
        IOSMiniPlayerBar(presentation: .solidDock, overlayHeight: Self.miniHeight)
            .nowPlayingTransitionSource(in: transitionNamespace)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: MiniPlayerFramePreference.self,
                                           value: proxy.frame(in: .global))
                }
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func tabRow(height: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                let isSelected = item.tab == selection
                Button {
                    if isSelected {
                        onReselect(item.tab)
                    } else {
                        AppTouchFeedback.perform()
                        selection = item.tab
                    }
                } label: {
                    VStack(spacing: showsLabels ? 3 : 0) {
                        tabIcon(item, selected: isSelected)
                            .font(.system(size: 22, weight: .semibold))
                        if showsLabels {
                            Text(item.title)
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(isSelected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.secondary))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(item.title))
                .accessibilityIdentifier("section-tab-\(item.tab.rawValue)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .frame(height: height)
    }

    @ViewBuilder
    private func tabIcon(_ item: GlassTabBar.Item, selected: Bool) -> some View {
        if #available(iOS 26.0, *) {
            SafariTabIcon(item: item, selected: selected)
        } else if item.icon == "dot.radiowaves.right" {
            Image(uiImage: GlassTabBar.radioImage)
        } else {
            Image(systemName: item.icon)
                .symbolVariant(selected ? .fill : .none)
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
    @State private var dismissAnchors = VerticalDockDismissAnchors()
    private let diameter = Theme.Layout.FloatingChrome.miniPlayerHeight

    var body: some View {
            let inset: CGFloat = size.width < 360 ? 10 : 18
            let isLandscape = size.width > size.height && size.width >= 600
            let playerWidth = max(0, size.width - inset * 2 - diameter - 8)
            // 圆钮与板块、账号菜单共用一个锚点。竖屏双排把锚点移至主播放器行；横屏单排与底栏齐平。
            let triggerBottom = bottomPadding + (dual && !isLandscape ? DualPlayerDock.firstRowCenter - diameter / 2 : 0)
            let railBottom = triggerBottom + diameter + 8
            ZStack(alignment: .bottomTrailing) {
                if accounts {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            accounts = false
                        }
                        .accessibilityHidden(true)
                }

                if dual {
                    DualPlayerDock(landscape: isLandscape)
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
                    .background(VerticalDockAnchorReporter { dismissAnchors.triggerView = $0 }.allowsHitTesting(false))
                    .padding(.trailing, inset)
                    .padding(.bottom, triggerBottom)

                // 常驻预热 UITabBarController 及其原生 Liquid Glass 背景，避免展开瞬间图标先出、背景晚一拍。
                VerticalGlassRail(items: items, selection: $selection, onReselect: onReselect,
                                  available: size.height - railBottom - 12)
                    .background(VerticalDockAnchorReporter { dismissAnchors.railView = $0 }.allowsHitTesting(false))
                    .accessibilityAction(.escape) { expanded = false }
                    .scaleEffect(expanded ? 1 : (reduceMotion ? 1 : 0.15), anchor: .bottom)
                    .opacity(expanded ? 1 : 0)
                    .allowsHitTesting(expanded)
                    .accessibilityHidden(!expanded)
                    .padding(.trailing, inset - (Theme.Layout.FloatingChrome.tabBarHeight - diameter) / 2)
                    .padding(.bottom, railBottom)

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
            .background(
                VerticalDockOutsideDismissHost(active: expanded, anchors: dismissAnchors) {
                    expanded = false
                }
                .allowsHitTesting(false)
            )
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

private final class VerticalDockDismissAnchors {
    weak var railView: UIView?
    weak var triggerView: UIView?
}

private struct VerticalDockAnchorReporter: UIViewRepresentable {
    let assign: (UIView?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        assign(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        assign(uiView)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        // weak 持有会自动置空
    }
}

/// 竖式底栏展开时监听窗口上的外部触控：不拦截、不消耗事件，
/// 点击或滑动底栏外任意区域时直接收起竖栏，同时原样执行底层点击/滚动。
private struct VerticalDockOutsideDismissHost: UIViewRepresentable {
    let active: Bool
    let anchors: VerticalDockDismissAnchors
    let onDismiss: () -> Void

    final class Host: UIView, UIGestureRecognizerDelegate {
        var active = false
        var anchors: VerticalDockDismissAnchors?
        var onDismiss: (() -> Void)?
        private lazy var probe = UITapGestureRecognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            probe.view?.removeGestureRecognizer(probe)
            probe.cancelsTouchesInView = false
            probe.delaysTouchesBegan = false
            probe.delaysTouchesEnded = false
            probe.delegate = self
            window?.addGestureRecognizer(probe)
        }

        func removeProbe() {
            probe.view?.removeGestureRecognizer(probe)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard active else { return false }
            if let rail = anchors?.railView, rail.window != nil,
               rail.bounds.contains(touch.location(in: rail)) {
                return false
            }
            if let trigger = anchors?.triggerView, trigger.window != nil,
               trigger.bounds.contains(touch.location(in: trigger)) {
                return false
            }
            let dismiss = onDismiss
            DispatchQueue.main.async { dismiss?() }
            return false
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host(frame: .zero)
        host.backgroundColor = .clear
        host.isUserInteractionEnabled = false
        host.active = active
        host.anchors = anchors
        host.onDismiss = onDismiss
        return host
    }

    func updateUIView(_ host: Host, context: Context) {
        host.active = active
        host.anchors = anchors
        host.onDismiss = onDismiss
    }

    static func dismantleUIView(_ host: Host, coordinator: ()) {
        host.removeProbe()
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
            .modifier(IOS26DockColorSync(colorScheme: colorScheme))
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

/// The accessory can change width independently of device orientation.
private struct SafariSongCaption: View {
    @EnvironmentObject private var player: PlayerService
    let track: Track
    @ObservedObject var cursor: LyricsCursor
    let primary, secondary: Color

    var body: some View {
        GeometryReader { geo in
            let size: CGFloat = geo.size.width < 150 ? 12 : 13
            let lines = player.currentTrack?.id == track.id ? player.lyrics?.lines ?? [] : []
            let index = cursor.activeIndex ?? -1
            let line = lines.indices.contains(index) ? lines[index] : nil
            let next = lines.indices.contains(index + 1) ? lines[index + 1].time : nil
            let text = line?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let metadata = [text.isEmpty ? "" : track.name, track.artistNames, track.album.name]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            VStack(alignment: .leading, spacing: 1) {
                if let line, !text.isEmpty {
                    SafariTimedText(clock: player.clock, segments: LyricStripPill.captionSegments(
                        line, next: next, width: max(1, geo.size.width - 2), size: size))
                } else {
                    Text(verbatim: track.name)
                }
                Text(verbatim: metadata)
                    .font(.system(size: 9))
                    .foregroundStyle(secondary)
            }
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(primary)
            .lineLimit(1)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .clipped()
        }
        .frame(height: 28)
        .environment(\.dynamicTypeSize, .large)
    }
}

private struct SafariTimedText: View {
    @ObservedObject var clock: PlaybackClock
    let segments: [(start: TimeInterval, text: String)]

    var body: some View {
        Text(verbatim: segments.last(where: { $0.start <= clock.progress })?.text ?? segments.first?.text ?? "")
    }
}

/// 只在新图可用时替换上一帧，切歌取消后不让旧请求覆盖新封面。
private struct MiniTrackArtwork: View {
    let url: URL?
    @State private var image: UIImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let cover = image ?? url.flatMap({ ImageCache.shared.cachedPreview(for: $0) }) {
                Image(uiImage: cover).resizable().scaledToFill()
                    .id(ObjectIdentifier(cover)).transition(.opacity)
            } else {
                Color.secondary.opacity(0.12).overlay(Image(systemName: "music.note").foregroundStyle(.secondary))
            }
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            let preview = ImageCache.shared.cachedPreview(for: url)
            if let preview { replace(preview) }
            let result = await ImageCache.shared.image(for: url)
            guard !Task.isCancelled else { return }
            replace(result ?? preview)
        }
    }

    private func replace(_ next: UIImage?) {
        guard !Task.isCancelled, image !== next else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { image = next }
    }
}

/// 每次触摸单独仲裁。拖动只在越过系统点击容差后接管，不屏蔽下一次轻点。
private struct MiniTrackGesture: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var offset: CGFloat
    let width: CGFloat
    @GestureState private var dragging = false
    @State private var horizontal: Bool?
    @State private var revision = 0

    private func open() {
        guard !player.showNowPlaying else { return }
        AppTouchFeedback.perform()
        player.showNowPlaying = true
    }

    func body(content: Content) -> some View {
        // 点按用 simultaneous 的普通 TapGesture，不要再套
        // drag.exclusively(before: LongPress.exclusively(before: Tap))
        // 三层仲裁：横屏时迷你条进 GlassEffectContainer + interactive
        // 玻璃（PlayerGlassMerger 仅横屏启用），系统玻璃的按压手势会
        // 让这套 exclusively 组合永远等不到失败信号，点封面没反应；
        // 竖屏不在玻璃容器里所以正常。普通点按与横滑拖动并行仲裁：
        // 轻点时拖动未过 minimumDistance 不接管、点按触发；横滑切歌
        // 时位移超点按容差，点按自动失败，不会误开全屏。
        content.highPriorityGesture(drag)
            .simultaneousGesture(TapGesture().onEnded { open() })
            .accessibilityAction { open() }
            .onChange(of: dragging) { active in
                if !active && horizontal != nil { horizontal = nil; settle() }
            }
    }

    private func settle() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.21)) { offset = 0 }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                let dx = value.translation.width
                if horizontal == nil {
                    revision &+= 1
                    horizontal = abs(dx) > abs(value.translation.height) * 1.15
                }
                guard horizontal == true else { return }
                let available = dx < 0 ? player.nextPreviewTrack != nil : player.previousPreviewTrack != nil
                let distance = available ? min(abs(dx), width) : min(24, abs(dx) * 0.22)
                offset = dx < 0 ? -distance : distance
            }
            .onEnded { value in
                let dx = value.translation.width
                let predicted = value.predictedEndTranslation.width
                let commit = abs(dx) >= min(56, max(34, width * 0.34)) ||
                    (abs(dx) >= 16 && dx * predicted > 0 && abs(predicted) >= 80)
                let locked = horizontal == true
                horizontal = nil
                guard locked, commit, abs(dx) > abs(value.translation.height),
                      player.miniPlayerTrack != nil, dx < 0 || player.previousPreviewTrack != nil else {
                    settle()
                    return
                }
                let before = player.miniPlayerTrack?.id
                let target = dx < 0 ? player.nextPreviewTrack : player.previousPreviewTrack
                AppTouchFeedback.perform()
                if dx < 0 { player.next() } else { player.previous() }
                guard let target, target.id != before, player.miniPlayerTrack?.id == target.id else {
                    settle()
                    return
                }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    offset = dx < 0 ? max(-width, dx) + width : min(width, dx) - width
                }
                let token = revision
                DispatchQueue.main.async { if revision == token { settle() } }
            }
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
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.ios26DockLockedColorScheme) private var dockScheme
    @State private var trackSwipeOffset: CGFloat = 0
    @State private var captionWidth: CGFloat = 140

    private var isInline: Bool { presentation == .inlineAccessory }

    private var primaryForeground: Color {
        guard let dockScheme else { return .primary }
        return IOS26DockPalette.primaryForeground(for: dockScheme)
    }

    private var secondaryForeground: Color {
        guard let dockScheme else { return .secondary }
        return IOS26DockPalette.secondaryForeground(for: dockScheme)
    }

    var body: some View {
        HStack(spacing: 4) {
            summary
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .modifier(MiniTrackGesture(offset: $trackSwipeOffset, width: captionWidth))
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint("打开正在播放")
                .accessibilityIdentifier("mini-player-now-playing")

            if !isInline && settings.miniPlayerTrackButtonsEnabled {
                transportButton(
                    symbol: "backward.fill",
                    size: 14,
                    weight: .semibold,
                    tint: secondaryForeground,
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
                tint: primaryForeground,
                label: player.isPlaying ? "暂停" : "播放",
                action: player.togglePlayPause
            )

            if !isInline && settings.miniPlayerTrackButtonsEnabled {
                transportButton(
                    symbol: "forward.fill",
                    size: 14,
                    weight: .semibold,
                    tint: secondaryForeground,
                    label: "下一首",
                    action: player.next
                )
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                if let dockScheme {
                    Capsule().fill(Color(IOS26DockPalette.uiBackingColor(isDark: dockScheme == .dark)))
                }
                MiniPlayerProgressFill(clock: player.clock, duration: player.duration, trackID: player.miniPlayerTrack?.id)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(expandGesture)
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: 8) {
            MiniTrackArtwork(url: player.miniPlayerTrack?.album.picUrl?.resizedImageURL(128))
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)

            ZStack(alignment: .leading) {
                if trackSwipeOffset > 0, let prev = player.previousPreviewTrack {
                    safariTrackLabels(for: prev)
                        .offset(x: trackSwipeOffset - captionWidth)
                }

                if (isInline || settings.miniPlayerLyricsEnabled), let track = player.miniPlayerTrack {
                    SafariSongCaption(track: track, cursor: player.lyricsCursor,
                                      primary: primaryForeground, secondary: secondaryForeground)
                        .offset(x: trackSwipeOffset)
                } else {
                    safariTrackLabels(for: player.miniPlayerTrack)
                        .offset(x: trackSwipeOffset)
                }

                if trackSwipeOffset < 0, let next = player.nextPreviewTrack {
                    safariTrackLabels(for: next)
                        .offset(x: trackSwipeOffset + captionWidth)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { if proxy.size.width > 1 { captionWidth = proxy.size.width } }
                        .onChange(of: proxy.size.width) { _, w in if w > 1 { captionWidth = w } }
                }
            }
            .clipped()
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(player.miniPlayerTrack == nil ? 0 : 1)
    }

    private func safariTrackLabels(for track: Track?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(track?.name ?? "")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(primaryForeground)
                .lineLimit(1)
            Text(track?.artistNames ?? "")
                .font(.system(size: 10))
                .foregroundStyle(secondaryForeground)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var artworkSize: CGFloat { isInline ? 28 : 32 }


    private func transportButton(
        symbol: String,
        size: CGFloat,
        weight: Font.Weight,
        tint: Color,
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
                guard abs(value.translation.height) > abs(value.translation.width) * 1.5 else { return }
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                guard !player.showNowPlaying else { return }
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
        case solidDock

        var isInline: Bool { self == .inlineAccessory }
        var drawsBackground: Bool { self == .legacyOverlay || self == .solidDock }
    }

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.ios26DockLockedColorScheme) private var dockScheme
    @Environment(\.openDestination) private var openDestination

    private var primaryForeground: Color {
        guard let dockScheme else { return .primary }
        return IOS26DockPalette.primaryForeground(for: dockScheme)
    }

    private var secondaryForeground: Color {
        guard let dockScheme else { return .secondary }
        return IOS26DockPalette.secondaryForeground(for: dockScheme)
    }
    let presentation: Presentation
    var overlayHeight: CGFloat? = nil
    var verticalWidth: CGFloat? = nil
    var onToggleLyrics: (() -> Void)?
    /// 横屏时和歌词、板块胶囊共用同一个玻璃容器，会让靠得够近的两片玻璃吸在一起。
    var morphNamespace: Namespace.ID? = nil

    @State private var showPlaybackQueue = false
    @State private var trackSwipeOffset: CGFloat = 0
    @State private var captionWidth: CGFloat = 140

    var body: some View {
        playerBarSurface
            .background {
                // 胶囊里封面和控制按钮之外的留白，也算「轻点一次进入」，
                // 免得点了条子却没反应。
                Color.clear
                    .contentShape(Rectangle())
                    // 同 MiniTrackGesture：普通点按，避免 exclusively
                    // 组合在横屏玻璃容器里被系统按压手势卡住。
                    .gesture(TapGesture().onEnded { showNowPlaying() })
            }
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

    @ViewBuilder
    private var playerBarSurface: some View {
        if presentation == .solidDock {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            let base = colorScheme == .dark
                ? Color(uiColor: .secondarySystemGroupedBackground)
                : Color(uiColor: .systemBackground)
            content
                .frame(height: overlayHeight ?? SolidBottomDock.miniHeight)
                .background {
                    ZStack {
                        base
                        Theme.accent.opacity(colorScheme == .dark ? 0.14 : 0.08)
                        MiniPlayerProgressFill(clock: player.clock, duration: player.duration, trackID: player.miniPlayerTrack?.id)
                    }
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Color(uiColor: .separator).opacity(colorScheme == .dark ? 0.35 : 0.18),
                                       lineWidth: 0.5)
                }
        } else if presentation.drawsBackground {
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
                .background {
                    MiniPlayerProgressFill(clock: player.clock, duration: player.duration, trackID: player.miniPlayerTrack?.id)
                }
                .nativeGlassCapsule()
                .glassMorphID("player", in: morphNamespace)
                .overlay {
                    Capsule()
                        .strokeBorder(.white.opacity(colorScheme == .dark ? 0.08 : 0.22),
                                      lineWidth: 0.5)
                }
        } else {
            content
                .background {
                    MiniPlayerProgressFill(clock: player.clock, duration: player.duration, trackID: player.miniPlayerTrack?.id)
                }
        }
    }

    private var transportWidth: CGFloat {
        guard let verticalWidth else { return 44 }
        let count: CGFloat = settings.miniPlayerTrackButtonsEnabled ? 4 : 2
        return min(44, max(32, (verticalWidth - 112) / count))
    }

    private var content: some View {
        HStack(spacing: verticalWidth == nil ? 4 : 0) {
            summarySlot
                .padding(.trailing, settings.miniPlayerTrackButtonsEnabled ? 0 : 4)
                .accessibilityIdentifier("mini-player-now-playing")


            if !presentation.isInline && settings.miniPlayerTrackButtonsEnabled {
                if player.isFMMode || player.isStyleRadioMode {
                    if let track = player.currentTrack {
                        let liked = account.isLiked(track)
                        FavoriteAccountButton(track: track) {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                                .foregroundStyle(liked ? Theme.heartColor : primaryForeground)
                                .frame(width: transportWidth, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    } else {
                        Image(systemName: "heart")
                            .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                            .foregroundStyle(primaryForeground.opacity(0.35))
                            .frame(width: transportWidth, height: 44)
                    }
                } else {
                    Button(action: player.previous) {
                        Image(systemName: "backward.fill")
                            .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                            .foregroundStyle(primaryForeground)
                            .frame(width: transportWidth, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("上一首")
                }
            }

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                    .foregroundStyle(primaryForeground)
                    .frame(width: transportWidth, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            if !presentation.isInline {
                if settings.miniPlayerTrackButtonsEnabled {
                    Button(action: player.next) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: transportWidth < 40 ? 16 : 19, weight: .heavy))
                            .foregroundStyle(primaryForeground)
                            .frame(width: transportWidth, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                    .accessibilityLabel("下一首")
                }

                Button {
                    showPlaybackQueue = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 18, weight: .heavy))
                        .foregroundStyle(primaryForeground)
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
        trackSummary(for: player.miniPlayerTrack)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .modifier(MiniTrackGesture(offset: $trackSwipeOffset, width: captionWidth))
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(nowPlayingAccessibilityLabel)
            .accessibilityHint("打开正在播放")
    }

    private func trackSummary(for track: Track?) -> some View {
        // 横屏迷你条被拉到与歌词胶囊同高（64），内容须垂直居中，
        // 否则封面/歌名贴顶、与右侧胶囊错位。
        HStack(alignment: presentation == .solidDock || (overlayHeight ?? 0) >= 64 ? .center : .top, spacing: presentation == .solidDock ? 10 : 8) {
            MiniTrackArtwork(url: track?.album.picUrl?.resizedImageURL(128))
                .frame(
                    width: artworkSize,
                    height: artworkSize
                )
                .clipShape(RoundedRectangle(cornerRadius: presentation == .solidDock ? 8 : Theme.Radius.small, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 1)

            ZStack(alignment: .leading) {
                if trackSwipeOffset > 0, let prev = player.previousPreviewTrack {
                    trackLabels(for: prev)
                        .offset(x: trackSwipeOffset - captionWidth)
                }

                if settings.miniPlayerLyricsEnabled, let track {
                    SafariSongCaption(track: track, cursor: player.lyricsCursor,
                                      primary: primaryForeground, secondary: secondaryForeground)
                        .offset(x: trackSwipeOffset)
                } else {
                    trackLabels(for: track)
                        .offset(x: trackSwipeOffset)
                }

                if trackSwipeOffset < 0, let next = player.nextPreviewTrack {
                    trackLabels(for: next)
                        .offset(x: trackSwipeOffset + captionWidth)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { if proxy.size.width > 1 { captionWidth = proxy.size.width } }
                        .onChange(of: proxy.size.width) { w in if w > 1 { captionWidth = w } }
                }
            }
            .clipped()
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(track == nil ? 0 : 1)
    }

    private func trackLabels(for track: Track?) -> some View {
        VStack(alignment: .leading, spacing: metadataSpacing) {
            Text(track?.name ?? "")
                .font(titleFont)
                .foregroundStyle(primaryForeground)
                .lineLimit(1)

            Text(track?.artistNames ?? "")
                .font(artistFont)
                .foregroundStyle(secondaryForeground)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var artworkSize: CGFloat {
        if presentation == .solidDock { return 40 }
        return presentation.isInline ? 28 : 32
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
                guard abs(value.translation.height) > abs(value.translation.width) * 1.5 else { return }
                guard NowPlayingPresentationMetrics.shouldExpandFromMiniPlayer(
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                ) else { return }
                showNowPlaying()
            }
    }

    private func showNowPlaying() {
        guard !player.showNowPlaying else { return }
        AppTouchFeedback.perform()
        player.showNowPlaying = true
    }
}

private struct MiniPlayerProgressShape: Shape {
    var fraction: Double

    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let w = max(0, min(rect.width, rect.width * fraction))
        return Path(CGRect(x: 0, y: 0, width: w, height: rect.height))
    }
}

private struct MiniPlayerProgressFill: View {
    @ObservedObject var clock: PlaybackClock
    let duration: TimeInterval
    let trackID: Int?
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        if settings.miniPlayerProgressEnabled, duration > 0 {
            let fraction = min(1, max(0, clock.progress / duration))
            // 与歌词胶囊共用统一的填充强度设置。
            MiniPlayerProgressShape(fraction: fraction)
                .fill(Theme.accent.opacity(settings.lyricProgressFillOpacity))
                .animation(.linear(duration: 0.28), value: fraction)
                .id(trackID)
                .clipShape(Capsule())
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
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
    @AppStorage("libraryLayoutStyle") private var libraryLayoutStyle = "list"
    @AppStorage("bigCoverSectionOrder") private var bigCoverSectionOrder = ""
    @Binding var showLogin: Bool
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @ObservedObject private var allLikedModel = AllPlatformLikedModel.shared
    @ObservedObject private var downloadManager = DownloadManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var hasUnreadMessages = false
    @State private var showQuickAccountPopover = false
    @State private var showBigCoverSectionSort = false
    @State private var bigCoverRecentTracks: [Track] = []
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
        @MainActor func sortItem(ownSource: String? = nil, canDelete: Bool = false) -> NamedPlaylist {
            switch self {
            case .allPlatformLiked:
                return NamedPlaylist(id: key, name: "全平台收藏", trackCount: 0,
                                     source: "本地聚合", subtitle: "自动汇总各平台收藏",
                                     coverURL: AllPlatformLikedModel.shared.rowCoverURL, canDelete: false)
            case .local(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.entries.count,
                                     source: "本地聚合", coverURL: p.coverURL, canDelete: canDelete)
            case .own(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.trackCount,
                                     source: ownSource, coverURL: p.coverURL?.resizedImageURL(80), canDelete: canDelete)
            case .ownQQ(let p):
                return NamedPlaylist(id: key, name: p.name, trackCount: p.trackCount,
                                     source: ownSource, coverURL: Self.qqCoverURL(p.coverURL), canDelete: canDelete)
            case .other(let e):
                return NamedPlaylist(id: key, name: e.playlist.name, trackCount: e.playlist.trackCount,
                                     source: e.platform.displayName, coverURL: e.playlist.coverURL?.resizedImageURL(80), canDelete: false)
            case .otherQQ(let e):
                return NamedPlaylist(id: key, name: e.playlist.name, trackCount: e.playlist.trackCount,
                                     source: "QQ 音乐", coverURL: Self.qqCoverURL(e.playlist.coverURL), canDelete: false)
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

    private func canDeleteCreatedRow(_ row: LibraryCreatedRow) -> Bool {
        switch row {
        case .local:
            return true
        case .own(let p):
            guard p.specialType != 5, account.authenticatedAccountID != nil else { return false }
            return ExtraPlatformAuthStore.shared.isLoggedIn || MusicClient.shared.authenticationFingerprint != nil
        case .ownQQ(let p):
            let dirid = p.dirid > 0 ? p.dirid : (qqAuth.createdPlaylists.first(where: { $0.id == p.id })?.dirid ?? 0)
            return qqAuth.isLoggedIn && dirid > 0 && dirid != 201 && qqAuth.likedPlaylist?.id != p.id
        case .allPlatformLiked, .other, .otherQQ:
            return false
        }
    }

    private func sortItems(for rows: [LibraryCreatedRow], ownSource: String? = nil) -> [NamedPlaylist] {
        rows.map { $0.sortItem(ownSource: ownSource, canDelete: canDeleteCreatedRow($0)) }
    }

    @MainActor
    private func deleteSortedPlaylist(_ item: NamedPlaylist) async throws {
        if item.id.hasPrefix("local:") {
            let localID = String(item.id.dropFirst("local:".count))
            guard localID != "all-platform-liked" else { return }
            guard LocalPlaylistStore.shared.deletePlaylist(id: localID) else {
                throw NSError(domain: "LocalPlaylistStore", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "未找到对应本地歌单"])
            }
            return
        }
        if item.id.hasPrefix("self:"), let playlistID = Int(item.id.dropFirst("self:".count)) {
            let isExtra = ExtraPlatformAuthStore.shared.isLoggedIn
            let owner = account.authenticatedAccountID
            let scope = account.offlineScope
            let binding = MusicClient.shared.authenticationFingerprint
            guard owner != nil, scope != nil, isExtra || binding != nil else {
                throw MusicAPIError.needLogin
            }
            if isExtra {
                try await MusicAPI.deletePlaylist(id: playlistID, binding: nil)
            } else if let binding {
                try await MusicAPI.deletePlaylist(id: playlistID, binding: binding)
            } else {
                throw MusicAPIError.needLogin
            }
            if let scope {
                await PlaylistSnapshotStore.shared.removePlaylist(id: playlistID, scope: scope)
            }
            guard owner == account.authenticatedAccountID, scope == account.offlineScope else { return }
            account.userPlaylists.removeAll { $0.id == playlistID }
            Task { await account.refreshLibrary() }
            return
        }
        if item.id.hasPrefix("qq:") {
            let rawID = String(item.id.dropFirst("qq:".count))
            // `qq:<accountID>:<playlistID>` 属于其他账号，仅删除当前登录 QQ 账号的 `qq:<playlistID>`。
            guard !rawID.contains(":"),
                  let summary = qqAuth.createdPlaylists.first(where: { $0.id == rawID }),
                  summary.dirid > 0, summary.dirid != 201, qqAuth.likedPlaylist?.id != summary.id else {
                throw NSError(domain: "QQMusicAuth", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "当前歌单不支持删除"])
            }
            try await qqAuth.deletePlaylist(dirid: summary.dirid)
        }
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
            libraryNavigationRow(destination: .allPlatformLiked) {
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
            libraryNavigationRow(destination: .localPlaylist(playlist.id)) {
                libraryCreatedLabel(item)
            }
            .modifier(LocalPlaylistDeletionMenu(playlist: playlist))
        case .own(let playlist):
            let destination = Destination.createdPlaylist(playlist.id)
            libraryPlaylistButton(destination: destination) {
                libraryCreatedLabel(item, breathingDestination: destination)
                    .task(id: playlist.coverURL) { await ImageCache.shared.prefetch(playlist.coverURL?.resizedImageURL(512)) }
            }
        case .other(let entry):
            let destination = Destination.otherCreatedPlaylist(entry)
            libraryPlaylistButton(destination: destination) {
                libraryCreatedLabel(item, breathingDestination: destination)
                    .task(id: entry.playlist.coverURL) { await ImageCache.shared.prefetch(entry.playlist.coverURL?.resizedImageURL(512)) }
            }
        case .ownQQ(let playlist):
            let destination = Destination.createdQQPlaylist(playlist)
            libraryPlaylistButton(destination: destination) {
                libraryCreatedLabel(item, breathingDestination: destination)
            }
        case .otherQQ(let row):
            let destination = Destination.createdQQSavedPlaylist(row)
            libraryPlaylistButton(destination: destination) {
                libraryCreatedLabel(item, breathingDestination: destination)
            }
        }
    }

    @ScaledMetric(relativeTo: .body) private var libraryMusicSize: CGFloat = 17

    private func libraryPlaylistButton<Label: View>(
        destination: Destination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            openDestination(destination)
        } label: {
            HStack(spacing: 8) {
                label()
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// iOS 16 上 List 内 `NavigationLink(value:)` 跳转到 `.inline` 二级页再返回时，
    /// cell 取消选中转场会触发导航栏大标题先居中缩小再跳回居左放大；改走与「我喜欢的音乐」
    /// 相同的 `openDestination` 路径可彻底避免。iOS 17+ 维持原 `NavigationLink`。
    @ViewBuilder
    private func libraryNavigationRow<Label: View>(
        destination: Destination,
        @ViewBuilder label: () -> Label
    ) -> some View {
        if #unavailable(iOS 17.0) {
            libraryPlaylistButton(destination: destination, label: label)
        } else {
            NavigationLink(value: destination, label: label)
        }
    }

    private func libraryCreatedLabel(_ item: NamedPlaylist, breathingDestination: Destination? = nil) -> some View {
        HStack(spacing: 12) {
            let thumb = CachedAsyncImage(url: item.coverURL, animated: false)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            if let breathingDestination {
                thumb.playlistPreloadBreathing(for: breathingDestination)
            } else {
                thumb
            }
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
                libraryPlaylistButton(destination: .playlist(liked.id)) {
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
            libraryNavigationRow(destination: .localPlaylists) {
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
                libraryNavigationRow(destination: .daily) {
                    Label("每日推荐", systemImage: "calendar")
                }
            }
        case "recents":
            libraryNavigationRow(destination: .recents) {
                Label("最近播放", systemImage: "clock.fill")
            }
        case "rank":
            libraryNavigationRow(destination: .listeningRank) {
                Label("听歌排行", systemImage: "chart.bar.xaxis")
            }
        case "collections":
            libraryNavigationRow(destination: .collections) {
                Label("我的收藏", systemImage: "star.fill")
            }
        case "downloads":
            NavigationLink(value: Destination.downloaded) {
                Label("我的下载", systemImage: "arrow.down.circle.fill")
            }
        case "cloud":
            if account.activePlatform == .netease || account.activePlatform == .kugou {
                libraryNavigationRow(destination: .cloud) {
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
    #if os(iOS)
    @State private var ios16LayoutSize: CGSize = UIScreen.main.bounds.size
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            if #unavailable(iOS 17.0) {
                let split = HomeView.splitsLandscape(ios16LayoutSize)
                Group {
                    if libraryLayoutStyle == "bigCover" {
                        bigCoverLibrary(isLandscape: split, containerWidth: ios16LayoutSize.width)
                    } else if split {
                        HStack(alignment: .center, spacing: 0) {
                            libraryList(columns: .left, splitHeight: ios16LayoutSize.height)
                                .frame(width: Self.libraryColumnWidth(in: ios16LayoutSize), height: ios16LayoutSize.height)
                            libraryList(columns: .right, splitHeight: ios16LayoutSize.height)
                                .frame(height: ios16LayoutSize.height)
                        }
                    } else {
                        libraryList(columns: .all)
                    }
                }
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: IOS16LibraryLayoutSizeKey.self, value: geo.size)
                    }
                    .allowsHitTesting(false)
                }
                .onPreferenceChange(IOS16LibraryLayoutSizeKey.self) { size in
                    guard size.width > 0, size.height > 0, size != ios16LayoutSize else { return }
                    ios16LayoutSize = size
                }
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
            } else {
                GeometryReader { geo in
                    let split = HomeView.splitsLandscape(geo.size)
                    Group {
                        if libraryLayoutStyle == "bigCover" {
                            bigCoverLibrary(isLandscape: split, containerWidth: geo.size.width)
                        } else if split {
                            // 横屏：左栏我的音乐，右栏创建/收藏的歌单（不放头像信息卡）。
                            // 两栏位置固定、等高，内容在栏内滚动并垂直居中对齐。
                            HStack(alignment: .center, spacing: 0) {
                                libraryList(columns: .left, splitHeight: geo.size.height)
                                    .frame(width: Self.libraryColumnWidth(in: geo.size), height: geo.size.height)
                                libraryList(columns: .right, splitHeight: geo.size.height)
                                    .frame(height: geo.size.height)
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
            }
            #else
            libraryList(columns: .all)
            #endif
        }
        .navigationTitle("我的")
        .task { allLikedModel.load() }
        .task(id: "\(libraryLayoutStyle)|\(account.offlineScope)") {
            guard libraryLayoutStyle == "bigCover" else { return }
            await loadBigCoverRecents()
        }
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
            PlaylistSortView(
                platform: "guest",
                items: sortItems(for: movedLocalRows),
                onDelete: { try await deleteSortedPlaylist($0) }
            )
        }
        .sheet(isPresented: $showQQPlaylistSort) {
            PlaylistSortView(
                platform: "qq",
                items: sortItems(for: createdRows(isQQ: true), ownSource: ownCreatedPlatformSource),
                onCreate: { showQQPlaylistSort = false; showNewPlaylist = true },
                onDelete: { try await deleteSortedPlaylist($0) }
            )
        }
        .sheet(isPresented: $showPlaylistSort) {
            PlaylistSortView(
                platform: "netease",
                items: sortItems(for: createdRows(isQQ: false), ownSource: ownCreatedPlatformSource),
                onCreate: { showPlaylistSort = false; showNewPlaylist = true },
                onDelete: { try await deleteSortedPlaylist($0) }
            )
        }
        .sheet(isPresented: $showBigCoverSectionSort) {
            bigCoverSectionSortSheet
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
        12 + min(300, max(218, (size.width - 24) * 0.34))
    }

    /// 横屏分栏时安全区已让出灵动岛一侧，两栏再各留 20pt 会中间缝过宽、
    /// 内容被挤。分栏改外侧 12 / 内侧 8，单栏保持 20。
    private func libraryColumnInsets(_ columns: HomeColumn) -> EdgeInsets {
        switch columns {
        case .all: return EdgeInsets(top: 8, leading: 20, bottom: 0, trailing: 20)
        case .left: return EdgeInsets(top: 4, leading: 12, bottom: 0, trailing: 8)
        case .right: return EdgeInsets(top: 4, leading: 8, bottom: 0, trailing: 12)
        }
    }

    /// 横屏分栏表头统一高度：右栏表头带排序/+按钮比左栏纯文字高，
    /// 不统一则两栏首卡顶部错位。
    private static let splitSectionHeaderHeight: CGFloat = 44

    /// 横屏分栏两栏相同的顶部占位：内容顶部锚点对齐（不再各自垂直
    /// 居中，内容高度不同必然顶部错位），等高栏内同一起始位置。
    /// 只留 6pt 呼吸边距让整体上移，表头固定后靠安全区+表头本身
    /// 与顶部标题区隔开，不会被遮挡。
    private func splitTopSpacerHeight(splitHeight: CGFloat) -> CGFloat {
        splitHeight > 0 ? 6 : 0
    }

    @ViewBuilder
    private func libraryList(columns: HomeColumn, splitHeight: CGFloat = 0) -> some View {
        if #available(iOS 26.0, *), libraryGlassOn {
            glassLibrary(columns: columns, splitHeight: splitHeight)
        } else if #available(iOS 18.0, *), libraryGlassOn {
            glassLibraryPre26(columns: columns, splitHeight: splitHeight)
        } else if #available(iOS 18.0, *), columns != .all {
            // 非玻璃横屏分栏：List 表头无法固定，改走同一套固定表头
            // 渲染（实色卡片），滑动只滑列表、标题固定。
            glassLibraryPre26(columns: columns, splitHeight: splitHeight, solidCard: true)
        } else if libraryGlassOn {
            legacyGlassLibrary(columns: columns, splitHeight: splitHeight)
        } else {
            List {
                // 非玻璃 List 横屏分栏同样垂直居中：顶部弹性占位行，
                // 内容超高时占位收起、栏内滚动（与玻璃版一致）。
                if columns != .all, splitHeight > 0 {
                    Section {
                        Color.clear
                            .frame(height: splitTopSpacerHeight(splitHeight: splitHeight))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                librarySections(columns: columns)
                Section {
                    PlayerClearanceSpacer()
                        .listRowBackground(Color.clear)
                }
            }
            .environment(\.defaultMinListRowHeight, 54)
            .scrollContentBackground(.automatic)
            .modifier(LibraryRowSpacing(enabled: false))
        }
    }

    @ViewBuilder
    private var pre26GlassCardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if customGlass {
            AnyuGlassSurface(shape: shape)
        } else {
            shape.fill(.thinMaterial)
        }
    }

    @available(iOS 18.0, *)
    @ViewBuilder
    private func glassLibraryPre26(columns: HomeColumn, splitHeight: CGFloat = 0, solidCard: Bool = false) -> some View {
        // 横屏分栏：表头放在滚动区外真正固定（pinnedViews 在
        // LazyVStack 外层 frame/padding 下真机不生效），滑动只滑列表卡片。
        let sectionsContent = ForEach(sections: librarySections(columns: columns)) { section in
                    if !section.content.isEmpty {
                        let baseRowHeight = section.containerValues.libraryRowMinHeight ?? (section.header.isEmpty ? 44 : 54)
                        let rowMinHeight = columns == .all ? baseRowHeight : min(baseRowHeight, 46)
                        let headerView = HStack {
                            ForEach(section.header) { $0 }
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .frame(height: columns == .all || section.header.isEmpty ? nil : Self.splitSectionHeaderHeight, alignment: .center)
                        .accessibilityAddTraits(.isHeader)
                        let cardView = VStack(spacing: 0) {
                            ForEach(section.content) { row in
                                row.frame(maxWidth: .infinity, minHeight: rowMinHeight, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                        .padding(.vertical, section.header.isEmpty ? 8 : 0)
                        .buttonStyle(LibraryGlassRowButtonStyle(showsChevron: !section.header.isEmpty, minHeight: rowMinHeight))
                        .background {
                            if solidCard {
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                            } else {
                                pre26GlassCardBackground
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        if columns == .all {
                            VStack(alignment: .leading, spacing: 8) {
                                if !section.header.isEmpty { headerView }
                                cardView
                            }
                        } else {
                            // 表头在滚动区外固定，列表卡片在区内滚动；
                            // clearance 进滚动内容，最后一项滚出底栏不被遮挡。
                            VStack(alignment: .leading, spacing: 10) {
                                if !section.header.isEmpty {
                                    headerView
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .frame(height: Self.splitSectionHeaderHeight)
                                }
                                ScrollView {
                                    VStack(spacing: 10) {
                                        cardView
                                        PlayerClearanceSpacer()
                                    }
                                }
                            }
                            .frame(maxHeight: .infinity, alignment: .top)
                        }
                    }
                }
        if columns == .all {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    sectionsContent
                    PlayerClearanceSpacer()
                }
                .padding(libraryColumnInsets(columns))
            }
        } else {
            // 两栏相同顶部占位+顶部锚点对齐；表头固定在滚动区外，
            // 各板块等分栏高、列表区内滚动。
            VStack(alignment: .leading, spacing: 10) {
                Color.clear.frame(height: splitTopSpacerHeight(splitHeight: splitHeight))
                sectionsContent
            }
            .padding(libraryColumnInsets(columns))
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    /// iOS 16–17 玻璃模式：与 iOS 26 的 `glassLibrary` 一致，每个板块（登录/我的音乐/创建的歌单/收藏的歌单）
    /// 共用一张 24pt 连续圆角玻璃卡片，不再借由 `List` 按行拆分成多条并被 10pt 系统圆角裁剪。
    @ViewBuilder
    private func legacyGlassSection<Header: View, Content: View>(
        showsChevron: Bool = true,
        rowMinHeight: CGFloat = 54,
        hasHeader: Bool = true,
        headerHeight: CGFloat? = nil,
        pinned: Bool = false,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let headerView = header()
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .frame(height: headerHeight, alignment: .center)
            .accessibilityAddTraits(.isHeader)
        let cardView = VStack(spacing: 0) {
            content()
        }
        .padding(.vertical, hasHeader ? 0 : 8)
        .buttonStyle(LibraryGlassRowButtonStyle(showsChevron: showsChevron, minHeight: rowMinHeight))
        .background { pre26GlassCardBackground }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        if pinned && hasHeader {
            // 横屏分栏：表头在滚动区外固定，列表卡片区内滚动，
            // clearance 进滚动内容防底栏遮挡。
            VStack(alignment: .leading, spacing: 10) {
                headerView
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.splitSectionHeaderHeight)
                ScrollView {
                    VStack(spacing: 10) {
                        cardView
                        PlayerClearanceSpacer()
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if hasHeader { headerView }
                cardView
            }
        }
    }

    @ViewBuilder
    private func legacyGlassLibrary(columns: HomeColumn, splitHeight: CGFloat = 0) -> some View {
        // 横屏分栏：表头在滚动区外固定（见 legacyGlassSection），滑动只滑列表。
        let sectionsContent = Group {
                // 横屏分栏不放头像信息卡，竖屏保留。
                if columns == .all {
                    legacyGlassSection(showsChevron: false, rowMinHeight: 44, hasHeader: false) {
                        EmptyView()
                    } content: {
                        libraryProfileContent
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                }

                if !account.hasAuthCookie && !qqAuth.isLoggedIn && !extraAuth.isLoggedIn {
                    let guestRows = libraryRowOrder.filter { $0 == "localPlaylists" || $0 == "downloads" }
                    if columns != .right, !guestRows.isEmpty {
                        legacyGlassSection(rowMinHeight: 46, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            Text("我的音乐")
                        } content: {
                            ForEach(guestRows, id: \.self) { key in
                                libraryRow(key)
                                    .font(.system(size: libraryMusicSize))
                                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }

                    if columns != .left, libraryShowsCreatedPlaylists, !movedLocalRows.isEmpty {
                        legacyGlassSection(rowMinHeight: 54, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            HStack {
                                Text("创建的歌单")
                                Spacer()
                                Button { showGuestPlaylistSort = true } label: {
                                    Image(systemName: "arrow.up.arrow.down")
                                }
                                .accessibilityLabel("歌单排序")
                            }
                        } content: {
                            ForEach(PlaylistOrderStore.ordered(movedLocalRows, platform: "guest", key: \.key)) { row in
                                libraryCreatedRow(row)
                                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }
                }

                if !account.hasAuthCookie && qqAuth.isLoggedIn {
                    let visibleQQRows = libraryRowOrder.filter(isQQLibraryRowVisible)
                    if columns != .right, !visibleQQRows.isEmpty {
                        legacyGlassSection(rowMinHeight: 46, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            Text("我的音乐")
                        } content: {
                            ForEach(visibleQQRows, id: \.self) { key in
                                qqLibraryRow(key)
                                    .font(.system(size: libraryMusicSize))
                                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }

                    let qqCreatedLists: [QQMusicAuth.PlaylistSummary] =
                        (settings.showLikedInCreated ? (qqAuth.likedPlaylist.map { [$0] } ?? []) : [])
                        + qqAuth.createdPlaylists
                    if columns != .left, libraryShowsCreatedPlaylists,
                       !qqCreatedLists.isEmpty || !movedLocalRows.isEmpty || (hasOtherAccountRows && !otherAccountRowsInNeteaseSection) {
                        legacyGlassSection(rowMinHeight: 54, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            HStack {
                                Text("创建的歌单")
                                Spacer()
                                Button { showQQPlaylistSort = true } label: {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .accessibilityLabel("歌单排序")
                                Button { showNewPlaylist = true } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                        } content: {
                            ForEach(orderedCreatedRows(isQQ: true)) { row in
                                libraryCreatedRow(row)
                                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }

                    if columns != .left, libraryShowsCollectedPlaylists, !qqAuth.collectedPlaylists.isEmpty {
                        legacyGlassSection(rowMinHeight: 54, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            Text("收藏的歌单")
                        } content: {
                            ForEach(qqAuth.collectedPlaylists) { playlist in
                                qqCollectedPlaylistRow(playlist)
                                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }
                }

                if account.hasAuthCookie || extraAuth.isLoggedIn {
                    let visibleMusicRows = libraryRowOrder.filter(isLibraryRowVisible)
                    if columns != .right, !visibleMusicRows.isEmpty {
                        legacyGlassSection(rowMinHeight: 46, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            Text("我的音乐")
                        } content: {
                            ForEach(visibleMusicRows, id: \.self) { key in
                                libraryRow(key)
                                    .font(.system(size: libraryMusicSize))
                                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }

                    if columns != .left, libraryShowsCreatedPlaylists,
                       !account.createdPlaylists.isEmpty || extraAuth.isLoggedIn || hasOtherAccountRows || !movedLocalRows.isEmpty {
                        legacyGlassSection(rowMinHeight: 54, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            HStack {
                                Text("创建的歌单")
                                Spacer()
                                Button { showPlaylistSort = true } label: {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .accessibilityLabel("歌单排序")
                                Button { showNewPlaylist = true } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                        } content: {
                            ForEach(orderedCreatedRows(isQQ: false)) { row in
                                libraryCreatedRow(row)
                                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }

                    if columns != .left, libraryShowsCollectedPlaylists, !account.subscribedPlaylists.isEmpty {
                        legacyGlassSection(rowMinHeight: 54, headerHeight: columns == .all ? nil : Self.splitSectionHeaderHeight, pinned: columns != .all) {
                            Text("收藏的歌单")
                        } content: {
                            ForEach(account.subscribedPlaylists) { playlist in
                                neteaseCollectedPlaylistRow(playlist)
                                    .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                    }
                }

        }
        if columns == .all {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    sectionsContent
                    PlayerClearanceSpacer()
                }
                .padding(libraryColumnInsets(columns))
            }
        } else {
            // 两栏相同顶部占位+顶部锚点对齐；表头固定在滚动区外，
            // 各板块等分栏高、列表区内滚动。
            VStack(alignment: .leading, spacing: 10) {
                Color.clear.frame(height: splitTopSpacerHeight(splitHeight: splitHeight))
                sectionsContent
            }
            .padding(libraryColumnInsets(columns))
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private var libraryProfileContent: some View {
        libraryProfileContent(wrapBio: false)
    }

    @ViewBuilder
    private func libraryProfileContent(wrapBio: Bool) -> some View {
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
                            .lineLimit(1)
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
                            .lineLimit(wrapBio ? nil : 1)
                            .fixedSize(horizontal: false, vertical: wrapBio)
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
                        .lineLimit(1)
                    Text(settings.displayedQQProfileBio(uin: qqAuth.uin, vipBadge: qqAuth.vipBadge))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(wrapBio ? nil : 1)
                        .fixedSize(horizontal: false, vertical: wrapBio)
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

    @ViewBuilder
    private func qqLibraryRow(_ key: String) -> some View {
        switch key {
        case "liked":
            if libraryShowsLiked, let liked = qqAuth.likedPlaylist {
                libraryPlaylistButton(destination: .createdQQPlaylist(liked)) {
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
                libraryNavigationRow(destination: .localPlaylists) {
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
                libraryNavigationRow(destination: .daily) {
                    Label { Text("每日推荐") } icon: { Image(systemName: "calendar").foregroundStyle(.primary) }
                }
            }
        case "recents":
            if libraryShowsRecents {
                libraryNavigationRow(destination: .recents) {
                    Label { Text("最近播放") } icon: { Image(systemName: "clock.fill").foregroundStyle(.primary) }
                }
            }
        case "rank":
            if libraryShowsRank {
                libraryNavigationRow(destination: .listeningRank) {
                    Label { Text("听歌排行") } icon: { Image(systemName: "chart.bar.xaxis").foregroundStyle(.primary) }
                }
            }
        case "collections":
            if libraryShowsCollections {
                libraryNavigationRow(destination: .collections) {
                    Label { Text("我的收藏") } icon: { Image(systemName: "star.fill").foregroundStyle(.primary) }
                }
            }
        case "downloads":
            if libraryShowsDownloads {
                libraryNavigationRow(destination: .downloaded) {
                    Label { Text("我的下载") } icon: { Image(systemName: "arrow.down.circle.fill").foregroundStyle(.primary) }
                }
            }
        default:
            EmptyView()
        }
    }

    private func qqCollectedPlaylistRow(_ playlist: QQMusicAuth.PlaylistSummary) -> some View {
        let destination = Destination.createdQQPlaylist(playlist)
        return libraryPlaylistButton(destination: destination) {
            HStack(spacing: 12) {
                CachedAsyncImage(url: URL(string: playlist.coverURL), animated: false)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .playlistPreloadBreathing(for: destination)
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

    private func neteaseCollectedPlaylistRow(_ playlist: PlaylistSummary) -> some View {
        let destination = Destination.playlist(playlist.id)
        return libraryPlaylistButton(destination: destination) {
            HStack(spacing: 12) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(120), animated: false)
                    .task(id: playlist.coverURL) { await ImageCache.shared.prefetch(playlist.coverURL?.resizedImageURL(512)) }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .playlistPreloadBreathing(for: destination)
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

    @available(iOS 26.0, *)
    @ViewBuilder
    private func glassLibrary(columns: HomeColumn, splitHeight: CGFloat = 0) -> some View {
        // One glass surface per section, but no shared List row that can activate multiple links.
        // 横屏分栏：表头放在滚动区外真正固定（pinnedViews 真机不生效），滑动只滑列表卡片。
        let sectionsContent = ForEach(sections: librarySections(columns: columns)) { section in
                    if !section.content.isEmpty {
                        let baseRowHeight = section.containerValues.libraryRowMinHeight ?? (section.header.isEmpty ? 44 : 54)
                        let rowMinHeight = columns == .all ? baseRowHeight : min(baseRowHeight, 46)
                        let headerView = HStack {
                            ForEach(section.header) { $0 }
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .frame(height: columns == .all || section.header.isEmpty ? nil : Self.splitSectionHeaderHeight, alignment: .center)
                        .accessibilityAddTraits(.isHeader)
                        let cardView = VStack(spacing: 0) {
                            ForEach(section.content) { row in
                                row.frame(maxWidth: .infinity, minHeight: rowMinHeight, alignment: .leading)
                                    .padding(.horizontal, 16)
                            }
                        }
                        .padding(.vertical, section.header.isEmpty ? 8 : 0)
                        .buttonStyle(LibraryGlassRowButtonStyle(showsChevron: !section.header.isEmpty, minHeight: rowMinHeight))
                        .navigationLinkIndicatorVisibility(.hidden)
                        .appGlassEffect(.clear, in: RoundedRectangle(cornerRadius: 24))
                        if columns == .all {
                            VStack(alignment: .leading, spacing: 8) {
                                if !section.header.isEmpty { headerView }
                                cardView
                            }
                        } else {
                            // 表头在滚动区外固定，列表卡片在区内滚动；
                            // clearance 进滚动内容，最后一项滚出底栏不被遮挡。
                            VStack(alignment: .leading, spacing: 10) {
                                if !section.header.isEmpty {
                                    headerView
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .frame(height: Self.splitSectionHeaderHeight)
                                }
                                ScrollView {
                                    VStack(spacing: 10) {
                                        cardView
                                        PlayerClearanceSpacer()
                                    }
                                }
                            }
                            .frame(maxHeight: .infinity, alignment: .top)
                        }
                    }
                }
        if columns == .all {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    sectionsContent
                    PlayerClearanceSpacer()
                }
                .padding(libraryColumnInsets(columns))
            }
        } else {
            // 两栏相同顶部占位+顶部锚点对齐；表头固定在滚动区外，
            // 各板块等分栏高、列表区内滚动。
            VStack(alignment: .leading, spacing: 10) {
                Color.clear.frame(height: splitTopSpacerHeight(splitHeight: splitHeight))
                sectionsContent
            }
            .padding(libraryColumnInsets(columns))
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private func librarySections(columns: HomeColumn) -> some View {
        Group {
            // Profile / Login header（横屏分栏去掉头像信息卡，竖屏保留）
            if columns == .all { Section {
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
                                    libraryPlaylistButton(destination: .createdQQPlaylist(liked)) {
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
                                    libraryNavigationRow(destination: .localPlaylists) {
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
                                    libraryNavigationRow(destination: .daily) {
                                        Label { Text("每日推荐") } icon: { Image(systemName: "calendar").foregroundStyle(.primary) }
                                    }
                                }
                            case "recents":
                                if libraryShowsRecents {
                                    libraryNavigationRow(destination: .recents) {
                                        Label { Text("最近播放") } icon: { Image(systemName: "clock.fill").foregroundStyle(.primary) }
                                    }
                                }
                            case "rank":
                                if libraryShowsRank {
                                    libraryNavigationRow(destination: .listeningRank) {
                                        Label { Text("听歌排行") } icon: { Image(systemName: "chart.bar.xaxis").foregroundStyle(.primary) }
                                    }
                                }
                            case "collections":
                                if libraryShowsCollections {
                                    libraryNavigationRow(destination: .collections) {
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
                            let destination = Destination.createdQQPlaylist(playlist)
                            libraryPlaylistButton(destination: destination) {
                                HStack(spacing: 12) {
                                    CachedAsyncImage(url: URL(string: playlist.coverURL), animated: false)
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .playlistPreloadBreathing(for: destination)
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
                            let destination = Destination.playlist(playlist.id)
                            libraryPlaylistButton(destination: destination) {
                                HStack(spacing: 12) {
                                    CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(120), animated: false)
                                        .task(id: playlist.coverURL) { await ImageCache.shared.prefetch(playlist.coverURL?.resizedImageURL(512)) }
                                        .frame(width: 40, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .playlistPreloadBreathing(for: destination)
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

    // MARK: - 大图主页（参考图三段式排布：快捷入口 + 最近播放横滑大卡 + 自建/收藏歌单双列大图）

    private struct BigCoverQuickEntry: Identifiable {
        let id: String
        let title: String
        let icon: String
        let tint: Color?
        let destination: Destination?
    }

    private var isGuestLibrary: Bool {
        !account.hasAuthCookie && !qqAuth.isLoggedIn && !extraAuth.isLoggedIn
    }

    private var isQQLibrary: Bool {
        !account.hasAuthCookie && qqAuth.isLoggedIn
    }

    private var bigCoverQuickEntries: [BigCoverQuickEntry] {
        let keys: [String]
        if isGuestLibrary {
            keys = libraryRowOrder.filter { $0 == "localPlaylists" || $0 == "downloads" }
        } else if isQQLibrary {
            keys = libraryRowOrder.filter { isQQLibraryRowVisible($0) && $0 != "recents" }
        } else {
            keys = libraryRowOrder.filter { isLibraryRowVisible($0) && $0 != "recents" }
        }
        return keys.compactMap { key in
            switch key {
            case "liked":
                if isQQLibrary {
                    guard let liked = qqAuth.likedPlaylist else { return nil }
                    return BigCoverQuickEntry(id: key, title: "喜欢 \(liked.trackCount)", icon: "heart.fill",
                                              tint: Theme.heartColor, destination: .createdQQPlaylist(liked))
                } else {
                    guard let liked = account.likedSongsPlaylist else { return nil }
                    return BigCoverQuickEntry(id: key, title: "喜欢 \(liked.trackCount)", icon: "heart.fill",
                                              tint: Theme.heartColor, destination: .playlist(liked.id))
                }
            case "localPlaylists":
                let label = localShelfCount > 0 ? "本地 \(localShelfCount)" : "本地聚合"
                return BigCoverQuickEntry(id: key, title: label, icon: "square.stack.3d.up.fill",
                                          tint: nil, destination: .localPlaylists)
            case "downloads":
                let count = downloadManager.downloadedTracks.count
                let label = count > 0 ? "下载 \(count)" : "我的下载"
                return BigCoverQuickEntry(id: key, title: label, icon: "arrow.down.circle.fill",
                                          tint: nil, destination: .downloaded)
            case "collections":
                return BigCoverQuickEntry(id: key, title: "收藏", icon: "star.fill",
                                          tint: nil, destination: .collections)
            case "daily":
                if account.activePlatform == .qishui { return nil }
                return BigCoverQuickEntry(id: key, title: "每日推荐", icon: "calendar",
                                          tint: nil, destination: .daily)
            case "cloud":
                guard account.activePlatform == .netease || account.activePlatform == .kugou else { return nil }
                return BigCoverQuickEntry(id: key, title: "云盘", icon: "icloud.fill",
                                          tint: nil, destination: .cloud)
            case "rank":
                return BigCoverQuickEntry(id: key, title: "排行", icon: "chart.bar.xaxis",
                                          tint: nil, destination: .listeningRank)
            default:
                return nil
            }
        }
    }

    private func loadBigCoverRecents() async {
        let scope = account.offlineScope
        let local = LocalPlayStatsStore.shared.recentSongs(accountScope: scope)
        // 若已有同账号缓存的合并结果，直接使用，避免返回主页时先被本地列表覆盖再被远端覆盖造成四格封面顺序闪烁。
        if let cached = BigCoverRecentsCache.tracks(for: scope), !cached.isEmpty {
            if bigCoverRecentTracks.map(\.id) != cached.map(\.id) {
                bigCoverRecentTracks = cached
            }
        } else if bigCoverRecentTracks.isEmpty {
            let localTracks = local.map(\.song)
            bigCoverRecentTracks = localTracks
        }
        guard !isGuestLibrary else {
            let localTracks = local.map(\.song)
            if bigCoverRecentTracks.map(\.id) != localTracks.map(\.id) {
                bigCoverRecentTracks = localTracks
            }
            BigCoverRecentsCache.store(localTracks, for: scope)
            return
        }
        let remote: [RecentPlay]
        if isQQLibrary {
            remote = await QQMusicAuth.shared.fetchRecentPlays()
        } else {
            remote = (try? await MusicAPI.recentSongs()) ?? []
        }
        guard !Task.isCancelled else { return }
        let merged = LocalPlayStatsStore.mergeRecents(remote: remote, local: local).map(\.song)
        BigCoverRecentsCache.store(merged, for: scope)
        if bigCoverRecentTracks.map(\.id) != merged.map(\.id) {
            bigCoverRecentTracks = merged
        }
    }

    private func bigCoverCreatedPlatformGroups(_ rows: [LibraryCreatedRow]) -> [(platform: String, rows: [LibraryCreatedRow])] {
        let activeName = isGuestLibrary ? "本地聚合" : account.activePlatform.displayName
        func groupName(for row: LibraryCreatedRow) -> String {
            switch row {
            case .own, .ownQQ: return activeName
            case .local, .allPlatformLiked: return "本地聚合"
            case .other(let entry): return entry.platform.displayName
            case .otherQQ: return MusicPlatform.qq.displayName
            }
        }
        var order: [String] = []
        var map: [String: [LibraryCreatedRow]] = [:]
        for row in rows {
            let name = groupName(for: row)
            if map[name] == nil { order.append(name) }
            map[name, default: []].append(row)
        }
        return order.compactMap { name in
            guard let list = map[name], !list.isEmpty else { return nil }
            return (platform: name, rows: list)
        }
    }

    private struct BigCoverPlaylistSection: Identifiable {
        enum Content {
            case created([LibraryCreatedRow])
            case collectedQQ([QQMusicAuth.PlaylistSummary])
            case collectedNetease([PlaylistSummary])
        }
        let id: String
        let title: String
        let count: Int
        let content: Content
    }

    private func orderedBigCoverSections() -> [BigCoverPlaylistSection] {
        let createdRowsList: [LibraryCreatedRow] = {
            if isGuestLibrary {
                return PlaylistOrderStore.ordered(movedLocalRows, platform: "guest", key: \.key)
            }
            return orderedCreatedRows(isQQ: isQQLibrary)
        }()
        let activePlatformName = isGuestLibrary ? "本地聚合" : account.activePlatform.displayName
        var sections: [BigCoverPlaylistSection] = []
        if libraryShowsCreatedPlaylists {
            let groups = bigCoverCreatedPlatformGroups(createdRowsList)
            if groups.isEmpty {
                sections.append(BigCoverPlaylistSection(
                    id: "created:\(activePlatformName)",
                    title: "自建歌单 · \(activePlatformName)",
                    count: 0,
                    content: .created([])
                ))
            } else {
                for group in groups {
                    sections.append(BigCoverPlaylistSection(
                        id: "created:\(group.platform)",
                        title: "自建歌单 · \(group.platform)",
                        count: group.rows.count,
                        content: .created(group.rows)
                    ))
                }
            }
        }
        if libraryShowsCollectedPlaylists && !isGuestLibrary {
            if isQQLibrary && !qqAuth.collectedPlaylists.isEmpty {
                sections.append(BigCoverPlaylistSection(
                    id: "collected:\(activePlatformName)",
                    title: "收藏歌单 · \(activePlatformName)",
                    count: qqAuth.collectedPlaylists.count,
                    content: .collectedQQ(qqAuth.collectedPlaylists)
                ))
            } else if !isQQLibrary && !account.subscribedPlaylists.isEmpty {
                sections.append(BigCoverPlaylistSection(
                    id: "collected:\(activePlatformName)",
                    title: "收藏歌单 · \(activePlatformName)",
                    count: account.subscribedPlaylists.count,
                    content: .collectedNetease(account.subscribedPlaylists)
                ))
            }
        }
        let savedOrder = bigCoverSectionOrder.split(separator: ",").map(String.init)
        guard !savedOrder.isEmpty else { return sections }
        func rank(_ id: String) -> Int {
            savedOrder.firstIndex(of: id) ?? savedOrder.count + 1
        }
        return sections.enumerated().sorted { a, b in
            let ra = rank(a.element.id), rb = rank(b.element.id)
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    @ViewBuilder
    private func bigCoverHeaderCard(quickEntries: [BigCoverQuickEntry], isLandscape: Bool, cardWidth: CGFloat) -> some View {
        let content = Group {
            if isLandscape && !quickEntries.isEmpty {
                // 横屏按底栏播放控制条与歌词条 46:54 的比例分界：左 46% 个人资料（个性签名自动换行），右 54% 快捷图标
                let leftWidth = max(200, floor(cardWidth * 0.46))
                let rightWidth = max(140, cardWidth - leftWidth - 1)
                HStack(alignment: .center, spacing: 0) {
                    libraryProfileContent(wrapBio: true)
                        .frame(width: leftWidth, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 0.5)
                        .padding(.vertical, 12)
                    bigCoverQuickRow(entries: quickEntries, availableWidth: rightWidth - 20)
                        .frame(width: rightWidth)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 10)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 0) {
                    libraryProfileContent(wrapBio: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)

                    if !quickEntries.isEmpty {
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 0.5)
                            .padding(.horizontal, 16)
                        bigCoverQuickRow(entries: quickEntries, availableWidth: cardWidth - 20)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                    }
                }
            }
        }
        if #available(iOS 26.0, *), libraryGlassOn {
            content
                .appGlassEffect(.clear, in: RoundedRectangle(cornerRadius: 24))
        } else if libraryGlassOn {
            content
                .background { pre26GlassCardBackground }
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground)))
        }
    }

    @ViewBuilder
    private func bigCoverLibrary(isLandscape: Bool, containerWidth: CGFloat) -> some View {
        let sections = orderedBigCoverSections()
        let quickEntries = bigCoverQuickEntries
        let effectiveWidth = containerWidth > 0 ? containerWidth : UIScreen.main.bounds.width
        // 横向展示两张半封面（与推荐页歌单口径一致）；横屏定宽 156pt
        let shelfCardWidth: CGFloat = isLandscape
            ? 156
            : max(104, floor((effectiveWidth - 32 - 24) / 2.5))

        ScrollView {
            LazyVStack(alignment: .leading, spacing: isLandscape ? 14 : 22) {
                // 顶部一体卡片：用户信息 + 圆形快捷入口共用一整块材质/大玻璃
                bigCoverHeaderCard(quickEntries: quickEntries, isLandscape: isLandscape, cardWidth: max(280, effectiveWidth - 32))
                    .padding(.horizontal, 16)

                // 第二段：最近播放横滑大封面卡片
                if libraryShowsRecents && (!isGuestLibrary || !bigCoverRecentTracks.isEmpty) {
                    bigCoverRecentsSection
                }

                // 第三段：按平台分节的歌单横向滑动栏（每栏横向两张半封面，支持按平台上下排序）
                ForEach(Array(sections.enumerated()), id: \.element.id) { index, section in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(section.title)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(.primary)
                            Text("\(section.count)")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if index == 0 {
                                Button {
                                    showBigCoverSectionSort = true
                                } label: {
                                    Image(systemName: "arrow.up.arrow.down")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                .accessibilityLabel("歌单排序")
                                if !isGuestLibrary {
                                    Button { showNewPlaylist = true } label: {
                                        Image(systemName: "plus")
                                            .font(.system(size: 18, weight: .medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityLabel("新建歌单")
                                }
                            }
                        }
                        .padding(.horizontal, 16)

                        switch section.content {
                        case .created(let rows):
                            if rows.isEmpty {
                                Text("暂无自建歌单")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 20)
                            } else {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 12) {
                                        ForEach(rows) { row in
                                            bigCoverCreatedCard(row, cardWidth: shelfCardWidth)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        case .collectedQQ(let playlists):
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(playlists) { playlist in
                                        bigCoverPlaylistTile(
                                            title: playlist.name,
                                            subtitle: "\(playlist.trackCount) 首",
                                            coverURL: URL(string: playlist.coverURL),
                                            destination: .createdQQPlaylist(playlist),
                                            cardWidth: shelfCardWidth
                                        )
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        case .collectedNetease(let playlists):
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(playlists) { playlist in
                                        bigCoverPlaylistTile(
                                            title: playlist.name,
                                            subtitle: "\(playlist.trackCount) 首",
                                            coverURL: playlist.coverURL?.resizedImageURL(360),
                                            destination: .playlist(playlist.id),
                                            cardWidth: shelfCardWidth
                                        )
                                    }
                                }
                                .padding(.horizontal, 16)
                            }
                        }
                    }
                }

                PlayerClearanceSpacer()
            }
            .padding(.top, 8)
        }
        .background(libraryGlassOn ? Color.clear : Color(uiColor: .systemGroupedBackground))
        .modifier(IOS16TransparentWallpaperNavBarModifier(enabled: libraryGlassOn))
    }

    @ViewBuilder
    private var bigCoverSectionSortSheet: some View {
        let current = orderedBigCoverSections()
        NavigationStack {
            List {
                Section {
                    ForEach(Array(current.enumerated()), id: \.element.id) { idx, sec in
                        HStack(spacing: 12) {
                            Text("\(idx + 1)")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sec.title)
                                    .font(.body)
                                Text("\(sec.count) 个歌单")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                guard idx > 0 else { return }
                                var ids = current.map(\.id)
                                ids.swapAt(idx, idx - 1)
                                bigCoverSectionOrder = ids.joined(separator: ",")
                            } label: {
                                Image(systemName: "chevron.up")
                                    .foregroundStyle(idx > 0 ? Color.accentColor : Color.secondary.opacity(0.3))
                            }
                            .buttonStyle(.plain)
                            .disabled(idx == 0)
                            Button {
                                guard idx + 1 < current.count else { return }
                                var ids = current.map(\.id)
                                ids.swapAt(idx, idx + 1)
                                bigCoverSectionOrder = ids.joined(separator: ",")
                            } label: {
                                Image(systemName: "chevron.down")
                                    .foregroundStyle(idx + 1 < current.count ? Color.accentColor : Color.secondary.opacity(0.3))
                            }
                            .buttonStyle(.plain)
                            .disabled(idx + 1 >= current.count)
                        }
                    }
                    .onMove { from, to in
                        var ids = current.map(\.id)
                        ids.move(fromOffsets: from, toOffset: to)
                        bigCoverSectionOrder = ids.joined(separator: ",")
                    }
                } footer: {
                    Text("按平台调整大图主页歌单分类的上下顺序（含本地聚合），仅影响本机展示。")
                }
                Section {
                    Button("恢复默认顺序") {
                        bigCoverSectionOrder = ""
                    }
                }
            }
            .navigationTitle("歌单排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showBigCoverSectionSort = false }
                }
            }
        }
    }

    @ViewBuilder
    private func bigCoverQuickRow(entries: [BigCoverQuickEntry], availableWidth: CGFloat = 0) -> some View {
        let count = entries.count
        let baseDiameter: CGFloat = {
            switch count {
            case 1: return 54
            case 2: return 54
            case 3: return 52
            case 4: return 48
            case 5: return 44
            case 6: return 40
            default: return 38
            }
        }()
        let maxFit = availableWidth > 0 && count > 0
            ? floor((availableWidth - CGFloat(max(count - 1, 0)) * 6) / CGFloat(count))
            : baseDiameter
        let diameter = max(32, min(baseDiameter, maxFit))
        let iconSize = max(15, round(diameter * 0.44))

        if count == 1, let entry = entries.first {
            HStack {
                Spacer()
                bigCoverQuickCircle(entry: entry, diameter: diameter, iconSize: iconSize)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 0) {
                ForEach(entries) { entry in
                    bigCoverQuickCircle(entry: entry, diameter: diameter, iconSize: iconSize)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func bigCoverQuickCircle(entry: BigCoverQuickEntry, diameter: CGFloat, iconSize: CGFloat) -> some View {
        Button {
            if let dest = entry.destination {
                AppTouchFeedback.perform()
                openDestination(dest)
            }
        } label: {
            Image(systemName: entry.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(entry.tint ?? .primary)
                .frame(width: diameter, height: diameter)
                .background(Circle().fill(Color.primary.opacity(libraryGlassOn ? 0.08 : 0.06)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(entry.title)
    }

    private struct BigCoverRecentPlaylistCard: Identifiable {
        let id: String
        let title: String
        let trackCount: Int
        let coverURL: URL?
        let destination: Destination
        let isPinkHeartFallback: Bool
    }

    private func bigCoverRecentPlaylistCards() -> [BigCoverRecentPlaylistCard] {
        var result: [BigCoverRecentPlaylistCard] = []
        var seen = Set<String>()
        func appendCard(_ card: BigCoverRecentPlaylistCard) {
            guard !seen.contains(card.id) else { return }
            seen.insert(card.id)
            result.append(card)
        }
        // 1. 我喜欢的音乐优先排在「已播歌曲」之后
        if isQQLibrary, let liked = qqAuth.likedPlaylist {
            appendCard(BigCoverRecentPlaylistCard(
                id: "qq:\(liked.id)",
                title: liked.name.isEmpty ? "我喜欢的音乐" : liked.name,
                trackCount: liked.trackCount,
                coverURL: URL(string: liked.coverURL),
                destination: .createdQQPlaylist(liked),
                isPinkHeartFallback: true
            ))
        } else if let liked = account.likedSongsPlaylist {
            appendCard(BigCoverRecentPlaylistCard(
                id: "self:\(liked.id)",
                title: liked.name.isEmpty ? "我喜欢的音乐" : liked.name,
                trackCount: liked.trackCount,
                coverURL: liked.coverURL?.resizedImageURL(240),
                destination: .playlist(liked.id),
                isPinkHeartFallback: true
            ))
        }
        // 2. 按当前平台/歌单顺序追加自建与收藏歌单
        let sections = orderedBigCoverSections()
        for sec in sections {
            switch sec.content {
            case .created(let rows):
                for row in rows {
                    let item = row.sortItem(ownSource: ownCreatedPlatformSource)
                    let dest: Destination
                    let url: URL?
                    let pink: Bool
                    switch row {
                    case .allPlatformLiked:
                        dest = .allPlatformLiked; url = allLikedModel.rowCoverURL; pink = true
                    case .local(let p):
                        dest = .localPlaylist(p.id); url = p.coverURL; pink = false
                    case .own(let p):
                        dest = .createdPlaylist(p.id); url = p.coverURL?.resizedImageURL(240); pink = false
                    case .other(let e):
                        dest = .otherCreatedPlaylist(e); url = e.playlist.coverURL?.resizedImageURL(240); pink = false
                    case .ownQQ(let p):
                        dest = .createdQQPlaylist(p); url = URL(string: p.coverURL); pink = false
                    case .otherQQ(let q):
                        dest = .createdQQSavedPlaylist(q); url = URL(string: q.playlist.coverURL); pink = false
                    }
                    appendCard(BigCoverRecentPlaylistCard(
                        id: row.key, title: item.name, trackCount: item.trackCount,
                        coverURL: url, destination: dest, isPinkHeartFallback: pink
                    ))
                }
            case .collectedQQ(let playlists):
                for p in playlists {
                    appendCard(BigCoverRecentPlaylistCard(
                        id: "qq-col:\(p.id)", title: p.name, trackCount: p.trackCount,
                        coverURL: URL(string: p.coverURL), destination: .createdQQPlaylist(p), isPinkHeartFallback: false
                    ))
                }
            case .collectedNetease(let playlists):
                for p in playlists {
                    appendCard(BigCoverRecentPlaylistCard(
                        id: "ne-col:\(p.id)", title: p.name, trackCount: p.trackCount,
                        coverURL: p.coverURL?.resizedImageURL(240), destination: .playlist(p.id), isPinkHeartFallback: false
                    ))
                }
            }
            if result.count >= 12 { break }
        }
        return Array(result.prefix(12))
    }

    @ViewBuilder
    private var bigCoverRecentsSection: some View {
        let playlistCards = bigCoverRecentPlaylistCards()
        VStack(alignment: .leading, spacing: 12) {
            Button {
                AppTouchFeedback.perform()
                openDestination(.recents)
            } label: {
                HStack {
                    Text("最近播放")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    // 卡片 1：「已播歌曲」始终在最前面（四格封面平滑淡入切换，不闪烁）
                    Button {
                        AppTouchFeedback.perform()
                        openDestination(.recents)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            bigCoverRecentMosaic
                                .frame(width: 116, height: 116)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                                        .padding(8)
                                }
                            Text("已播歌曲")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(bigCoverRecentTracks.count) 首")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: 116, alignment: .leading)
                    }
                    .buttonStyle(.plain)

                    // 后续卡片：按顺序排列歌单，下方显示歌单名与曲目数
                    ForEach(playlistCards) { card in
                        Button {
                            AppTouchFeedback.perform()
                            openDestination(card.destination)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Group {
                                    if let coverURL = card.coverURL {
                                        CachedAsyncImage(url: coverURL, animated: false)
                                    } else if card.isPinkHeartFallback {
                                        ZStack {
                                            Color.pink.opacity(0.32)
                                            Image(systemName: "heart.fill")
                                                .font(.system(size: 46))
                                                .foregroundStyle(.white)
                                        }
                                    } else {
                                        ZStack {
                                            Color.secondary.opacity(0.14)
                                            Image(systemName: "music.note.list")
                                                .font(.system(size: 32))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .frame(width: 116, height: 116)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                                        .padding(8)
                                }
                                Text(card.title)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(card.trackCount > 0 ? "\(card.trackCount) 首" : "本地聚合")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 116, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private var bigCoverRecentMosaic: some View {
        let covers: [URL] = {
            var seen = Set<URL>()
            var result: [URL] = []
            for track in bigCoverRecentTracks {
                guard let url = track.album.picUrl?.resizedImageURL(180), !seen.contains(url) else { continue }
                seen.insert(url)
                result.append(url)
                if result.count == 4 { break }
            }
            return result
        }()
        if covers.count >= 4 {
            VStack(spacing: 1) {
                HStack(spacing: 1) {
                    SmoothMosaicCoverTile(url: covers[0])
                    SmoothMosaicCoverTile(url: covers[1])
                }
                HStack(spacing: 1) {
                    SmoothMosaicCoverTile(url: covers[2])
                    SmoothMosaicCoverTile(url: covers[3])
                }
            }
        } else if let first = covers.first {
            SmoothMosaicCoverTile(url: first)
        } else {
            ZStack {
                Color.secondary.opacity(0.16)
                Image(systemName: "clock.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func bigCoverCreatedCard(_ row: LibraryCreatedRow, cardWidth: CGFloat) -> some View {
        let item = row.sortItem(ownSource: ownCreatedPlatformSource)
        let subtitle: String = {
            if let custom = item.subtitle, !custom.isEmpty { return custom }
            return "\(item.trackCount) 首"
        }()
        switch row {
        case .allPlatformLiked:
            bigCoverPlaylistTile(title: "全平台收藏", subtitle: "本地聚合 · 自动汇总",
                                 coverURL: allLikedModel.rowCoverURL, destination: .allPlatformLiked,
                                 cardWidth: cardWidth, isPinkHeartFallback: true)
        case .local(let playlist):
            bigCoverPlaylistTile(title: playlist.name, subtitle: subtitle,
                                 coverURL: playlist.coverURL, destination: .localPlaylist(playlist.id),
                                 cardWidth: cardWidth)
                .modifier(LocalPlaylistDeletionMenu(playlist: playlist))
        case .own(let playlist):
            bigCoverPlaylistTile(title: playlist.name, subtitle: subtitle,
                                 coverURL: playlist.coverURL?.resizedImageURL(360), destination: .createdPlaylist(playlist.id),
                                 cardWidth: cardWidth)
        case .other(let entry):
            bigCoverPlaylistTile(title: entry.playlist.name, subtitle: subtitle,
                                 coverURL: entry.playlist.coverURL?.resizedImageURL(360), destination: .otherCreatedPlaylist(entry),
                                 cardWidth: cardWidth)
        case .ownQQ(let playlist):
            bigCoverPlaylistTile(title: playlist.name, subtitle: subtitle,
                                 coverURL: URL(string: playlist.coverURL), destination: .createdQQPlaylist(playlist),
                                 cardWidth: cardWidth)
        case .otherQQ(let qrow):
            bigCoverPlaylistTile(title: qrow.playlist.name, subtitle: subtitle,
                                 coverURL: URL(string: qrow.playlist.coverURL), destination: .createdQQSavedPlaylist(qrow),
                                 cardWidth: cardWidth)
        }
    }

    private func bigCoverPlaylistTile(
        title: String,
        subtitle: String,
        coverURL: URL?,
        destination: Destination,
        cardWidth: CGFloat,
        isPinkHeartFallback: Bool = false
    ) -> some View {
        Button {
            AppTouchFeedback.perform()
            openDestination(destination)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear
                    .frame(width: cardWidth, height: cardWidth)
                    .overlay {
                        if let coverURL {
                            CachedAsyncImage(url: coverURL, animated: false)
                        } else if isPinkHeartFallback {
                            ZStack {
                                Color.pink.opacity(0.28)
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 38))
                                    .foregroundStyle(.white)
                            }
                        } else {
                            ZStack {
                                Color.secondary.opacity(0.14)
                                Image(systemName: "music.note.list")
                                    .font(.system(size: 32))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                            .padding(8)
                    }
                    .playlistPreloadBreathing(for: destination)

                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: cardWidth, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 仅作用于 iOS 16：开启玻璃/壁纸时隐藏滚动后的导航栏纯白底色，让壁纸自然贯通到顶部状态栏。
@MainActor
private enum BigCoverRecentsCache {
    private static var byScope: [String: [Track]] = [:]
    static func tracks(for scope: String?) -> [Track]? { scope.flatMap { byScope[$0] } }
    static func store(_ tracks: [Track], for scope: String?) {
        guard let scope else { return }
        byScope[scope] = tracks
    }
}

private struct SmoothMosaicCoverTile: View {
    let url: URL?
    @State private var currentImage: UIImage?
    @State private var loadedURL: URL?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            if let img = currentImage ?? url.flatMap({ ImageCache.shared.cachedPreview(for: $0) }) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .id(ObjectIdentifier(img))
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .task(id: url) {
            guard let url, url != loadedURL else { return }
            if currentImage == nil, let preview = ImageCache.shared.cachedPreview(for: url) {
                currentImage = preview
                loadedURL = url
            }
            if let loaded = await ImageCache.shared.image(for: url), !Task.isCancelled {
                loadedURL = url
                if loaded !== currentImage {
                    let shouldAnimate = currentImage != nil && !reduceMotion
                    if shouldAnimate {
                        withAnimation(.easeInOut(duration: 0.35)) { currentImage = loaded }
                    } else {
                        currentImage = loaded
                    }
                }
            }
        }
    }
}

private struct IOS16TransparentWallpaperNavBarModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #unavailable(iOS 17.0), enabled {
            content.toolbarBackground(.hidden, for: .navigationBar)
        } else {
            content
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

/// 一整页的壁纸层：横屏只认横屏那张、竖屏只认竖屏那张（与安卓 var(--lib-wall-p)/var(--lib-wall-l) 一一对应），
/// 上面压一层纱保证卡片上的字在花哨壁纸上也读得清。
struct LibraryWallpaperBackground: View {
    let portrait: Data
    let landscape: Data
    let enabled: Bool
    @ObservedObject private var wallpapers = ThemeWallpapers.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geo in
            let landscapeMode = geo.size.width > geo.size.height
            let slot = wallpapers.resolved(WallpaperSlot(dark: colorScheme == .dark, landscape: landscapeMode))
            let data = wallpapers.active[slot] ?? (landscapeMode ? landscape : portrait)
            if enabled, let image = LibraryWallpaperCache.image(data) {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .overlay {
                        if colorScheme == .light {
                            Color.white.opacity(0.26)
                        } else {
                            Color.black.opacity(0.34)
                        }
                    }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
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
    /// 拖动 seek 中的目标百分比：非 nil 时填充跟手（不受填充开关限制，
    /// 关了填充也能靠它看拖到哪），且不走 tick 的 0.45 秒线性补平。
    var overrideFraction: Double? = nil

    private var fraction: CGFloat {
        if let overrideFraction {
            return min(max(CGFloat(overrideFraction), 0), 1)
        }
        guard settings.lyricProgressFillEnabled, duration > 0 else { return 0 }
        return min(max(CGFloat(clock.progress / duration), 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(Theme.accent.opacity(
                    overrideFraction == nil
                        ? settings.lyricProgressFillOpacity
                        : max(settings.lyricProgressFillOpacity, 0.20)
                ))
                .frame(width: geo.size.width * fraction)
                .animation(overrideFraction == nil ? .linear(duration: 0.45) : nil,
                           value: fraction)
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
    @Environment(\.ios26DockLockedColorScheme) private var dockScheme

    private var primaryForeground: Color {
        guard let dockScheme else { return .primary }
        return IOS26DockPalette.primaryForeground(for: dockScheme)
    }

    private var secondaryForeground: Color {
        guard let dockScheme else { return .secondary }
        return IOS26DockPalette.secondaryForeground(for: dockScheme)
    }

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
                    .foregroundStyle(secondaryForeground)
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
                .offset(y: (k + 1 >= rows.count || rows[k + 1].text.isEmpty) ? Self.rowHeight / 2 : 0)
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
                             weight: .semibold, color: primaryForeground,
                             alignment: textAlignment,
                             // 三条停摆条件：不在播、底栏正在形变、播放页盖在上面。
                             // 停下时 `update` 会重绘一次，画面冻在当前进度，落位后接着走。
                             playing: player.isPlaying && !morphing && !player.showNowPlaying)
        } else {
            Text(row.text.isEmpty ? " " : row.text)
                .font(Font(lyricFont))
                .foregroundStyle(isCurrent ? primaryForeground : secondaryForeground)
                .lineLimit(1)
        }
    }

    /// 安卓 `lyricPlan`：逐字有的按词折排、没有的按字折排；
    /// 每排记自己的开始时间，拆成几排就按几个时间点上移。
    static func captionSegments(_ line: LyricLine, next: TimeInterval?, width: CGFloat,
                                size: CGFloat) -> [(start: TimeInterval, text: String)] {
        plan(lines: [line], maxWidth: width, font: .systemFont(ofSize: size, weight: .semibold),
             followingTime: next ?? line.end).map { ($0.start, $0.text) }
    }

    private static func plan(lines: [LyricLine], maxWidth: CGFloat, font: PlatformFont,
                             followingTime: TimeInterval? = nil) -> [Row] {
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
                let span = max(1, (next?.time ?? followingTime ?? line.time + 4000) - line.time)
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

private struct IOS16LibraryLayoutSizeKey: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

struct IOS16LargeTitleRootModifier: ViewModifier {
    var enabled: Bool = true

    func body(content: Content) -> some View {
        if #unavailable(iOS 17.0), enabled {
            content
                .navigationBarTitleDisplayMode(.large)
                .background(IOS16LargeTitleRootEnforcer().allowsHitTesting(false))
        } else {
            content
        }
    }
}

/// iOS 16 上从 `.inline` 二级页退回主界面时，SwiftUI NavigationStack 常把根页
/// `largeTitleDisplayMode` 退回 `.automatic` 或短暂关闭 `prefersLargeTitles`，
/// 导致标题先居中变小、卡顿后再跳回居左大标题。在转场前强制钉住根页为 `.always`。
private struct IOS16LargeTitleRootEnforcer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.enforceLargeTitle()
    }

    final class Controller: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            enforceLargeTitle()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enforceLargeTitle()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            enforceLargeTitle()
        }

        func enforceLargeTitle() {
            guard let nav = navigationController else { return }
            if !nav.navigationBar.prefersLargeTitles {
                nav.navigationBar.prefersLargeTitles = true
            }
            if let root = nav.viewControllers.first,
               root.navigationItem.largeTitleDisplayMode != .always {
                root.navigationItem.largeTitleDisplayMode = .always
            }
        }
    }
}

/// iOS 16 专用播放器覆盖层：用常驻预热的独立 `UIHostingController` + Core Animation
/// `CGAffineTransform` 位移替代 SwiftUI 条件 `.transition`/`.offset`，避免每次进出
/// 重建整个播放器与 Metal 背景视图树，也避免动画期间触发主窗口重绘；关闭后移出视图树
/// 自动暂停 Metal 渲染，再次打开零构建成本、全程 GPU 合成跟手顺滑。
private struct IOS16NowPlayingOverlay<Content: View>: UIViewControllerRepresentable {
    let isPresented: Bool
    let reduceMotion: Bool
    let travelHeight: CGFloat
    @ViewBuilder let content: () -> Content

    func makeUIViewController(context: Context) -> ContainerController {
        ContainerController()
    }

    func updateUIViewController(_ controller: ContainerController, context: Context) {
        controller.apply(
            isPresented: isPresented,
            reduceMotion: reduceMotion,
            travelHeight: travelHeight,
            makeRootView: { AnyView(content()) }
        )
    }

    final class ContainerController: UIViewController {
        private var host: UIHostingController<AnyView>?
        private var dismissSnapshot: UIView?
        private var currentPresented = false
        private var currentTravelHeight: CGFloat = max(UIScreen.main.bounds.height, UIScreen.main.bounds.width)
        private var animationToken = 0

        override func loadView() {
            let v = PassthroughView()
            v.backgroundColor = .clear
            v.clipsToBounds = true
            v.isUserInteractionEnabled = false
            view = v
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleMemoryWarning),
                name: UIApplication.didReceiveMemoryWarningNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            syncHostGeometry()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            syncHostGeometry()
        }

        @objc private func handleMemoryWarning() {
            guard !currentPresented, let host, host.view.superview == nil else { return }
            self.host = nil
        }

        private func syncHostGeometry() {
            guard let host, host.view.superview === view else { return }
            let size = view.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            if host.view.bounds.size != size {
                host.view.bounds = CGRect(origin: .zero, size: size)
            }
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            if host.view.center != center {
                host.view.center = center
            }
            // `.ignoresSafeArea()` 会让 SwiftUI 把代表视图控制器的 safeAreaInsets 归零，
            // 这里按窗口真实安全区补回差值，确保播放页顶部避让灵动岛/状态栏且横竖屏自动同步。
            if let windowInsets = view.window?.safeAreaInsets {
                let current = view.safeAreaInsets
                let target = UIEdgeInsets(
                    top: max(0, windowInsets.top - current.top),
                    left: max(0, windowInsets.left - current.left),
                    bottom: max(0, windowInsets.bottom - current.bottom),
                    right: max(0, windowInsets.right - current.right)
                )
                if host.additionalSafeAreaInsets != target {
                    host.additionalSafeAreaInsets = target
                }
            }
        }

        func apply(isPresented: Bool, reduceMotion: Bool, travelHeight: CGFloat, makeRootView: () -> AnyView) {
            currentTravelHeight = max(travelHeight, max(view.bounds.height, view.bounds.width))
            view.isUserInteractionEnabled = isPresented
            (view as? PassthroughView)?.passesThrough = !isPresented

            let wasPresented = currentPresented
            currentPresented = isPresented

            if isPresented {
                let resumeOffsetY: CGFloat? = {
                    guard let snap = dismissSnapshot else { return nil }
                    let currentY = snap.layer.presentation()?.affineTransform().ty ?? snap.transform.ty
                    snap.removeFromSuperview()
                    dismissSnapshot = nil
                    return currentY
                }()

                let rootView = makeRootView()
                let isColdMount = (host == nil)
                let hosting = host ?? {
                    let h = UIHostingController(rootView: rootView)
                    h.view.backgroundColor = .clear
                    h.view.clipsToBounds = false
                    self.host = h
                    return h
                }()

                if !isColdMount {
                    hosting.rootView = rootView
                }

                let wasDetached = (hosting.view.superview == nil)
                if wasDetached {
                    addChild(hosting)
                    view.addSubview(hosting.view)
                    hosting.didMove(toParent: self)
                    syncHostGeometry()
                }

                if !wasPresented {
                    animationToken += 1
                    let startY = resumeOffsetY ?? currentTravelHeight
                    if wasDetached {
                        UIView.performWithoutAnimation {
                            hosting.view.alpha = reduceMotion ? 0 : 1
                            hosting.view.transform = reduceMotion
                                ? .identity
                                : CGAffineTransform(translationX: 0, y: startY)
                            if isColdMount {
                                hosting.view.layoutIfNeeded()
                            }
                        }
                    }
                    if reduceMotion {
                        UIView.animate(
                            withDuration: 0.22,
                            delay: 0,
                            options: [.beginFromCurrentState, .allowUserInteraction]
                        ) {
                            hosting.view.alpha = 1
                            hosting.view.transform = .identity
                        }
                    } else {
                        UIView.animate(
                            withDuration: 0.36,
                            delay: 0,
                            usingSpringWithDamping: 0.92,
                            initialSpringVelocity: 0,
                            options: [.beginFromCurrentState, .allowUserInteraction]
                        ) {
                            hosting.view.alpha = 1
                            hosting.view.transform = .identity
                        }
                    }
                }
            } else if wasPresented, let hosting = host, hosting.view.superview === view {
                // 下拉/关闭退出时先截取 Render Server 静态快照并立即移出活体宿主视图：
                // 1. 立即暂停 Metal 背景流光（CAMetalLayer）与 SwiftUI 内部更新，消除双层不同步造成的残影；
                // 2. 全程只平移一张 GPU 静态纹理，零掉帧、无拖影。
                animationToken += 1
                let token = animationToken
                let travel = currentTravelHeight

                dismissSnapshot?.removeFromSuperview()
                dismissSnapshot = nil

                if !reduceMotion, let snap = hosting.view.snapshotView(afterScreenUpdates: false) {
                    snap.frame = view.bounds
                    snap.transform = hosting.view.transform
                    snap.isUserInteractionEnabled = false
                    view.addSubview(snap)
                    dismissSnapshot = snap

                    hosting.willMove(toParent: nil)
                    hosting.view.removeFromSuperview()
                    hosting.removeFromParent()

                    UIView.animate(
                        withDuration: 0.26,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                        animations: {
                            snap.transform = CGAffineTransform(translationX: 0, y: travel)
                        },
                        completion: { [weak self, weak snap] _ in
                            snap?.removeFromSuperview()
                            if let self, self.dismissSnapshot === snap {
                                self.dismissSnapshot = nil
                            }
                        }
                    )
                } else {
                    let finishDismiss: () -> Void = { [weak self, weak hosting] in
                        guard let self, let hosting, self.animationToken == token, !self.currentPresented else { return }
                        hosting.willMove(toParent: nil)
                        hosting.view.removeFromSuperview()
                        hosting.removeFromParent()
                    }
                    if reduceMotion {
                        UIView.animate(
                            withDuration: 0.2,
                            delay: 0,
                            options: [.beginFromCurrentState, .allowUserInteraction],
                            animations: {
                                hosting.view.alpha = 0
                            },
                            completion: { _ in finishDismiss() }
                        )
                    } else {
                        UIView.animate(
                            withDuration: 0.26,
                            delay: 0,
                            options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                            animations: {
                                hosting.view.transform = CGAffineTransform(translationX: 0, y: travel)
                            },
                            completion: { _ in finishDismiss() }
                        )
                    }
                }
            }
        }
    }

    private final class PassthroughView: UIView {
        var passesThrough = true
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard !passesThrough else { return nil }
            return super.hitTest(point, with: event)
        }
    }
}
#endif
