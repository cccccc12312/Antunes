import SwiftUI

@MainActor
final class HomeViewModel: ObservableObject {
    /// Shared so the loaded page survives sidebar switches (no skeleton flash).
    static let shared = HomeViewModel()

    enum State {
        case idle, loading, loaded
        case error(String)
    }

    /// The personalized radar family — global playlist IDs whose content is
    /// generated per logged-in account (same list YesPlayMusic special-cases).
    static let radarPlaylistIDs = [
        3_136_952_023, // 私人雷达
        2_829_883_282, // 华语私人雷达
        2_829_816_518, // 欧美私人雷达
        2_829_896_389, // 日系私人雷达
    ]

    struct RadarPlaylist: Identifiable, Hashable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }

    @Published var state: State = .idle
    /// 服务端 `/homepage/block/page` 归纳出的板块（推荐歌单 / 近期云村热播 / 排行榜 …）。
    /// 拿不到时为空，页面退回下面那套本地拼出来的板块。
    @Published var sections: [HomeFeedSection] = []
    @Published var recommendPlaylists: [PlaylistSummary] = []
    @Published var radarPlaylists: [RadarPlaylist] = []
    @Published var toplists: [ToplistItem] = []
    @Published var newAlbums: [AlbumSummary] = []
    @Published var topArtists: [ArtistSummary] = []

    private(set) var loadedAccountID: Int?
    private(set) var loadedScope: String?
    private var loadGeneration = 0
    private var didFinishLoad = false
    private var loadedHomeAccountID: Int?

    func load(accountID: Int?, scope: String? = nil, force: Bool = false, neteaseOnly: Bool = false) async {
        let scope = scope ?? AccountStore.shared.offlineScope
        let session = SavedNeteaseSession.shared
        let owner = neteaseOnly ? session.homeAccountID : accountID
        let client = neteaseOnly ? (session.client() ?? session.guestClient) : nil
        await ProviderPlatformOverride.run(as: neteaseOnly ? .netease : nil) {
            await MusicAPI.$homeClient.withValue(client) {
                await loadPage(accountID: accountID, scope: scope, owner: owner, force: force)
            }
        }
    }

    private func loadPage(accountID: Int?, scope: String?, owner: Int?, force: Bool) async {
        guard !Task.isCancelled, accountID == AccountStore.shared.authenticatedAccountID,
              scope == AccountStore.shared.offlineScope else { return }
        if !force, loadedAccountID == accountID, loadedScope == scope, loadedHomeAccountID == owner, didFinishLoad { return }
        didFinishLoad = false
        loadGeneration += 1
        let generation = loadGeneration
        if loadedAccountID != accountID || loadedScope != scope || loadedHomeAccountID != owner {
            state = .loading
            recommendPlaylists = []
            radarPlaylists = []
            toplists = []
            newAlbums = []
            topArtists = []
            sections = []
        }
        loadedAccountID = accountID
        loadedScope = scope
        loadedHomeAccountID = owner
        if case .loaded = state {} else { state = .loading }
        func isCurrent() -> Bool {
            generation == loadGeneration && accountID == AccountStore.shared.authenticatedAccountID
                && scope == AccountStore.shared.offlineScope && !Task.isCancelled
        }

        async let blocksTask = try? MusicAPI.homepageBlocks()
        async let albumsTask = try? MusicAPI.newAlbums(limit: 20)
        async let artistsTask = try? MusicAPI.topArtists()

        let wasLoaded: Bool
        if case .loaded = state { wasLoaded = true } else { wasLoaded = false }
        let primary = HomeFeed.sections(from: await blocksTask ?? [])
        guard isCurrent() else { return }
        if !primary.isEmpty, !wasLoaded {
            sections = primary
            state = .loaded
        }

        let missing = Set(HomeFeedSlot.allCases).subtracting(primary.map(\.slot))
        async let playlistsTask = missing.contains(.recommendedPlaylists)
            ? await fetchRecommendPlaylists(loggedIn: owner != nil) : []
        async let toplistsTask = missing.contains(.charts) ? (try? await MusicAPI.toplists()) : nil
        async let topSongsTask = missing.contains(.recentlyTrending) || missing.contains(.regionalHits)
            ? (try? await MusicAPI.hotChartSongs(limit: 24)) : nil
        async let tailoredTask = missing.contains(.tailoredRecommendation)
            ? (try? await MusicAPI.personalizedNewSongs(limit: 12)) : nil
        async let roamingTask = owner != nil && missing.contains(.likedSongRoaming)
            ? (try? await MusicAPI.personalFM()) : nil
        async let mineTask = missing.contains(.personalPlaylists)
            ? await fetchOwnedPlaylists(uid: owner) : []
        async let radarTask = missing.contains(.radarPlaylists) ? await fetchRadarPlaylists() : []
        async let similarTask = owner != nil && missing.contains(.likedSongRecommendations)
            ? await fetchSimilarSongs(uid: owner) : []
        let (playlists, lists, albums, artists, topSongs, tailored, roaming, mine, radar, similar) =
            await (playlistsTask, toplistsTask, albumsTask, artistsTask,
                   topSongsTask, tailoredTask, roamingTask, mineTask, radarTask, similarTask)
        guard isCurrent() else { return }

        recommendPlaylists = playlists
        let hot = topSongs ?? []
        let visibleToplists = (lists ?? []).filter { Self.featuredToplistIDs.contains($0.id) }
        let fallbacks = HomeFeedFallbacks(
            recommendedPlaylists: playlists.prefix(12).map(HomeFeedPlaylist.init),
            charts: visibleToplists.prefix(12).map(HomeFeedPlaylist.init),
            radarPlaylists: radar.map(HomeFeedPlaylist.init),
            personalPlaylists: mine.prefix(12).map(HomeFeedPlaylist.init),
            recentlyTrending: Array(hot.prefix(12)),
            regionalHits: Array(hot.dropFirst(12).prefix(12)),
            tailored: tailored ?? [],
            roaming: roaming ?? [],
            similar: Array(similar.prefix(12))
        )
        let filledSections = HomeFeed.filling(primary, with: fallbacks)
        let nextAlbums = albums ?? []
        let nextArtists = Array((artists ?? []).shuffled().prefix(6))
        let applyUpdate = {
            self.recommendPlaylists = playlists
            self.sections = filledSections
            self.toplists = visibleToplists
            self.newAlbums = nextAlbums
            self.topArtists = nextArtists
            self.radarPlaylists = radar
            self.state = playlists.isEmpty && nextAlbums.isEmpty && filledSections.isEmpty
                ? .error(String(localized: "网络连接失败", bundle: AppLanguage.bundle)) : .loaded
        }
        if wasLoaded {
            withAnimation(.easeInOut(duration: 0.22)) {
                applyUpdate()
            }
        } else {
            applyUpdate()
        }
        if isCurrent(), case .loaded = state { didFinishLoad = true }
    }

    /// 官方榜里挑出来放在首页的那几个。
    static let featuredToplistIDs: Set<Int> = [19_723_756, 3_779_629, 2_884_035, 3_778_678, 60198]

    /// 「根据你喜爱的歌曲推荐」的兜底：拿喜欢的歌当种子走心动模式。
    private func fetchSimilarSongs(uid: Int?) async -> [Track] {
        guard let uid else { return [] }
        if MusicAPI.homeClient == nil,
           let liked = AccountStore.shared.likedSongsPlaylist,
           let seed = AccountStore.shared.likedTrackIDs.first {
            return (try? await MusicAPI.intelligenceList(songID: seed, playlistID: liked.id)) ?? []
        }
        async let playlists = try? MusicAPI.userPlaylists(uid: uid)
        async let likes = try? MusicAPI.likedTrackIDs(uid: uid)
        let (lists, ids) = await (playlists, likes)
        guard let liked = lists?.first(where: { $0.specialType == 5 }), let seed = ids?.first else { return [] }
        return (try? await MusicAPI.intelligenceList(songID: seed, playlistID: liked.id)) ?? []
    }

    /// 自己创建的歌单（「…的歌单」板块的兜底）。
    private func fetchOwnedPlaylists(uid: Int?) async -> [PlaylistSummary] {
        guard let uid else { return [] }
        let all = (try? await MusicAPI.userPlaylists(uid: uid, limit: 200)) ?? []
        return all.filter { $0.creator?.userId == uid && !$0.subscribed }
    }

    private func fetchRadarPlaylists() async -> [RadarPlaylist] {
        let briefs = await withTaskGroup(of: (Int, MusicAPI.PlaylistBrief.Body?).self) { group in
            for id in Self.radarPlaylistIDs {
                group.addTask {
                    (id, try? await MusicAPI.playlistBrief(id: id))
                }
            }
            var byID: [Int: MusicAPI.PlaylistBrief.Body] = [:]
            for await (id, brief) in group {
                if let brief { byID[id] = brief }
            }
            return byID
        }
        return Self.radarPlaylistIDs.compactMap { id in
            guard let brief = briefs[id] else { return nil }
            // Names arrive as "今天从《…》听起|私人雷达" — split into title/subtitle.
            let parts = (brief.name ?? "").components(separatedBy: "|")
            let title = parts.count > 1 ? parts.last! : (brief.name ?? String(localized: "雷达歌单", bundle: AppLanguage.bundle))
            let subtitle = parts.count > 1 ? parts.dropLast().joined(separator: "|") : nil
            return RadarPlaylist(id: id, title: title, subtitle: subtitle, coverURL: brief.coverImgUrl)
        }
    }

    private func fetchRecommendPlaylists(loggedIn: Bool) async -> [PlaylistSummary] {
        if loggedIn {
            async let recommend = try? MusicAPI.recommendResource()
            async let personalized = try? MusicAPI.personalizedPlaylists(limit: 30)
            let head = await recommend ?? []
            let tail = await personalized ?? []
            var seen = Set<Int>()
            return (head + tail).filter { seen.insert($0.id).inserted }
        }
        return (try? await MusicAPI.personalizedPlaylists(limit: 30)) ?? []
    }
}

struct HomeView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    /// 网易云板块单独一份模型：多平台推荐页里它是「别的平台的首页」，
    /// 与当前平台共用 `HomeViewModel.shared` 会互相清空对方的已加载状态。
    @StateObject private var isolatedModel = HomeViewModel()
    @ObservedObject private var sharedModel = HomeViewModel.shared
    private var model: HomeViewModel { neteaseOnly ? isolatedModel : sharedModel }
    /// 当前平台（网易云）自己的推荐页也用同一个可折叠标题。
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""
    /// 内嵌形态：作为「多平台推荐」里的网易云板块出现时，不套 ScrollView、不显示导航标题。
    private var embedded = false
    /// 以「网易云」身份内嵌：即使当前激活的是别的平台，也按网易云取数。
    private var neteaseOnly = false
    #if os(iOS)
    @State private var ios16LayoutSize: CGSize = UIScreen.main.bounds.size
    #endif

    init(embedded: Bool = false, neteaseOnly: Bool = false) {
        self.embedded = embedded
        self.neteaseOnly = neteaseOnly
    }

    var body: some View {
        if embedded {
            embeddedBody
        } else if showsMultiPlatformFeed {
            // 多平台形态：推荐页就是按设置顺序排的块列表，当前平台也是其中一块。
            HomeFeedBlocksShelf()
        } else if qqAuth.isLoggedIn && !account.hasAuthCookie {
            QQHomeView()
        } else if extraAuth.activePlatform == .qishui && !account.hasAuthCookie {
            QishuiHomeView()
        } else if extraAuth.activePlatform == .kugou && !account.hasAuthCookie {
            KugouHomeView()
        } else if extraAuth.activePlatform == .bodian && !account.hasAuthCookie {
            BodianHomeView()
        } else if extraAuth.activePlatform == .spotify && !account.hasAuthCookie {
            SpotifyHomeView()
        } else if extraAuth.activePlatform == .appleMusic && !account.hasAuthCookie {
            AppleMusicHomeView()
        } else {
        Group {
        #if os(iOS)
        Group {
            if #unavailable(iOS 17.0) {
                Group {
                    if model.loadedAccountID == account.authenticatedAccountID,
                       model.loadedScope == account.offlineScope,
                       case .loaded = model.state, HomeView.splitsLandscape(ios16LayoutSize) {
                        HStack(alignment: .top, spacing: 0) {
                            landscapeColumn(side: .left, width: ios16LayoutSize.width / 2)
                            landscapeColumn(side: .right, width: ios16LayoutSize.width / 2)
                        }
                    } else {
                        ScrollView { stateBody(ios16LayoutSize) }
                    }
                }
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: IOS16HomeLayoutSizeKey.self, value: geometry.size)
                    }
                    .allowsHitTesting(false)
                }
                .onPreferenceChange(IOS16HomeLayoutSizeKey.self) { size in
                    guard size.width > 0, size.height > 0, size != ios16LayoutSize else { return }
                    ios16LayoutSize = size
                }
            } else {
                GeometryReader { geometry in
                    if model.loadedAccountID == account.authenticatedAccountID,
                       model.loadedScope == account.offlineScope,
                       case .loaded = model.state, HomeView.splitsLandscape(geometry.size) {
                        // 横屏：两栏各是独立的 ScrollView，竖滑和横划都只作用于手指所在的
                        // 半屏；文字用设计字号，只让卡片和间距适应半宽，不整体等比缩小。
                        HStack(alignment: .top, spacing: 0) {
                            landscapeColumn(side: .left, width: geometry.size.width / 2)
                            landscapeColumn(side: .right, width: geometry.size.width / 2)
                        }
                    } else {
                        ScrollView { stateBody(geometry.size) }
                    }
                }
            }
        }
        #else
        GeometryReader { geometry in
            ScrollView { stateBody(geometry.size) }
        }
        #endif
        }
        .navigationTitle("推荐")
        .task(id: "\(account.authenticatedAccountID ?? -1)|\(account.offlineScope ?? "")") {
            await model.load(accountID: account.authenticatedAccountID, scope: account.offlineScope, neteaseOnly: neteaseOnly)
        }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task {
                await model.load(accountID: account.authenticatedAccountID, scope: account.offlineScope, force: true, neteaseOnly: neteaseOnly)
            }
        }
        .onChange(of: dailyRefresh.homeRefreshToken) { _ in
            Task {
                await model.load(accountID: account.authenticatedAccountID, scope: account.offlineScope, force: true, neteaseOnly: neteaseOnly)
            }
        }
        }
    }

    private var homeShortcuts: [HomeSupplement] {
        HomeSupplement.shortcuts.filter {
            showsHomeSection($0.rawValue) && ($0 != .heartbeat || account.hasAuthCookie)
        }
    }

    private var embeddedBody: some View {
        let size = CGSize(width: 393, height: 852)
        return VStack(alignment: .leading, spacing: 0) {
            stateBody(size)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: "\(account.authenticatedAccountID ?? -1)|\(account.offlineScope ?? "")|\(SavedNeteaseSession.shared.homeAccountID ?? -1)") {
            await model.load(accountID: account.authenticatedAccountID, scope: account.offlineScope, neteaseOnly: neteaseOnly)
        }
    }

    @ViewBuilder
    private func stateBody(_ size: CGSize) -> some View {
        if model.loadedAccountID != account.authenticatedAccountID || model.loadedScope != account.offlineScope {
            unloadedBody { loadingBody }
        } else {
            switch model.state {
            case .idle, .loading:
                unloadedBody { loadingBody }
            case .error(let message):
                unloadedBody {
                    ErrorStateView(message: message) {
                        Task { await model.load(accountID: account.authenticatedAccountID, scope: account.offlineScope, force: true, neteaseOnly: neteaseOnly) }
                    }
                    .frame(minHeight: 400)
                }
            case .loaded:
                loadedBody(cardSize: singleColumnCardSize(size))
            }
        }
    }

    private func unloadedBody<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            if !homeShortcuts.isEmpty {
                featureCards(width: FeatureCard.designWidth, gap: 16, shortcuts: homeShortcuts)
                    .padding(.top, 8)
            }
            content()
        }
    }

    private func singleColumnCardSize(_ size: CGSize) -> CGFloat {
        #if os(iOS)
        return max(1, (size.width - 2 * Theme.Layout.contentInset - 32) / 3)
        #else
        return Theme.Layout.fittedShelfCardSize(availableWidth: size.width,
                                                leadingInset: Theme.Layout.contentInset)
        #endif
    }

    /// 开着别的平台时，推荐页改为「按设置顺序的块列表」，当前平台也作为其中一块。
    private var showsMultiPlatformFeed: Bool {
        !embedded && HomeFeedBlock.sanitized(homeFeedBlocks, active: account.activePlatform).count > 1
    }

#if os(iOS)
    /// 横屏单栏：自己的滚动视图 + 半宽布局。卡片宽度按半宽重算，字号保持设计值，
    /// 所以文字不会再跟着卡片一起缩到一半。
    private func landscapeColumn(side: HomeColumn, width: CGFloat) -> some View {
        // 半栏里三张 feature 卡要「等比例缩小塞满左半」：内边距和间距同比收一半，
        // 剩下的宽度三等分（与安卓 --hs:0.5 的算法一致）。
        let inset = max(8, Theme.Layout.contentInset * 0.5)
        let gap: CGFloat = 10
        let featureWidth = max(96, (width - 2 * inset - 2 * gap) / 3)
        return ScrollView {
            loadedBody(cardSize: max(1, (width - 2 * Theme.Layout.contentInset - 32) / 3),
                       featureCardWidth: featureWidth,
                       featureGap: gap,
                       columns: side)
        }
        .frame(width: width)
        // 两栏各是独立 ScrollView：系统自动选的时候只给一半挂顶边模糊，
        // 另一半直接顶到屏幕上沿（右边看起来没有顶栏）。两栏都显式指定 soft。
        .compatSymmetricTopEdgeEffect()
    }
    #endif

    /// 横屏且宽 >= 540 时推荐页分左右两栏（左：feature 三卡 / 推荐歌单 /
    /// 雷达歌单；右：排行榜 / 新碟上架 / 推荐歌手），两栏各自独立滚动。
    static func splitsLandscape(_ size: CGSize) -> Bool {
        size.width > size.height && size.width >= 540
    }

    private var loadingBody: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(0..<3, id: \.self) { _ in
                        SkeletonView(cornerRadius: Theme.Radius.large)
                            .frame(width: 230, height: 132)
                    }
                }
            }
            SkeletonShelf()
            SkeletonShelf()
        }
        .padding(Theme.Layout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // 推荐页板块不再提供管理开关，固定全部展示。
    private func showsHomeSection(_ key: String) -> Bool { true }

    private func loadedBody(cardSize: CGFloat,
                            featureCardWidth: CGFloat = FeatureCard.designWidth,
                            featureGap: CGFloat = 16,
                            columns: HomeColumn = .all) -> some View {
        #if os(iOS)
        let albumRowHeight = cardSize + 50
        let artistSize = cardSize
        let artistRowHeight = cardSize + 40
        #else
        let albumRowHeight = Theme.Layout.coverShelfHeight
        let artistSize: CGFloat = 128
        let artistRowHeight = Theme.Layout.artistShelfHeight
        #endif
        let visibleSections = model.sections.filter { showsHomeSection($0.slot.rawValue) }
        return LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            if !homeShortcuts.isEmpty, columns != .right {
                featureCards(width: featureCardWidth, gap: featureGap, shortcuts: homeShortcuts)
                    .padding(.top, 8)
            }


            if !model.sections.isEmpty {
                // 板块顺序、标题都以服务端下发的为准（参考实现的九个板块，
                // 不含「根据你听过的热门节目推荐」）。横屏分栏时按序号分到左右两栏。
                ForEach(Array(visibleSections.enumerated()), id: \.element.id) { index, section in
                    if columns == .all || (columns == .left) == (index % 2 == 0) {
                        sectionShelf(section)
                    }
                }
            } else {
                // 服务端没给板块（未登录或接口失败）时，退回本地拼的这套。
                if columns != .right, showsHomeSection(HomeFeedSlot.recommendedPlaylists.rawValue), !model.recommendPlaylists.isEmpty {
                    Shelf(title: "推荐歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(Array(model.recommendPlaylists.prefix(12).enumerated()), id: \.element.id) { index, playlist in
                            playlistCard(playlist)
                                .staggeredAppearance(index: index, id: "home-rec-\(playlist.id)")
                        }
                    }
                }

                if columns != .right, showsHomeSection(HomeFeedSlot.radarPlaylists.rawValue), !model.radarPlaylists.isEmpty {
                    Shelf(title: "雷达歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(model.radarPlaylists) { radar in
                            let destination = Destination.recommendedPlaylist(radar.id, .netease, radar: true)
                            Button {
                                openDestination(destination)
                            } label: {
                                CoverCardBody(
                                    coverURL: radar.coverURL?.resizedImageURL(384),
                                    title: radar.title,
                                    subtitle: radar.subtitle,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit
                                ) {
                                    playPlaylist(radar.id)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                    }
                }

                if columns != .left, showsHomeSection(HomeFeedSlot.charts.rawValue), !model.toplists.isEmpty {
                    Shelf(title: "排行榜", seeAll: nil, rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(model.toplists) { toplist in
                            let destination = Destination.recommendedPlaylist(toplist.id, .netease, chart: true)
                            Button {
                                openDestination(destination)
                            } label: {
                                toplistCard(toplist)
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                    }
                }

            }

            // 新碟上架 / 推荐歌手：不在参考实现的九板块里，本项目保留，固定排在它们之后。
            if columns != .left, showsHomeSection(HomeSupplement.newAlbums.rawValue), !model.newAlbums.isEmpty {
                Shelf(title: "新碟上架", rowHeight: albumRowHeight) {
                    ForEach(model.newAlbums) { album in
                        albumCard(album, size: cardSize)
                    }
                }
            }

            if columns != .left, showsHomeSection(HomeSupplement.topArtists.rawValue), !model.topArtists.isEmpty {
                Shelf(title: account.activePlatform == .kugou ? "热门歌手" : "推荐歌手", rowHeight: artistRowHeight) {
                    ForEach(model.topArtists) { artist in
                        artistCard(artist, size: artistSize)
                    }
                }
            }

            // 横屏分栏时左右两栏都需要底部让位，避免滑到底部时被悬浮播放条/底栏压住；
            // 内嵌进「多平台推荐」的块不加：底部让位归外层滚动容器，
            // 否则每块末尾多出一整条播放条高度，块与块之间出现大段空白。
            if !embedded { PlayerClearanceSpacer() }
        }
        .padding(.top, Theme.Layout.pageTopPadding)
        .padding(.bottom, embedded || columns != .all ? 0 : Theme.Layout.contentInset - 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Server sections

    /// 一个服务端板块。歌单走封面卡，歌曲走「封面 + 歌名 + 歌手」的小卡。
    @ViewBuilder
    private func sectionShelf(_ section: HomeFeedSection) -> some View {
        switch section.content {
        case .playlists(let playlists):
            Shelf(title: LocalizedStringKey(section.title),
                  rowHeight: Theme.Layout.coverShelfHeight) {
                ForEach(playlists) { playlist in
                    let destination: Destination = switch section.slot {
                    case .charts: .recommendedPlaylist(playlist.id, .netease, chart: true)
                    case .radarPlaylists: .recommendedPlaylist(playlist.id, .netease, radar: true)
                    default: .recommendedPlaylist(playlist.id, .netease)
                    }
                    Button {
                        openDestination(destination)
                    } label: {
                        CoverCardBody(
                            coverURL: playlist.coverURL?.resizedImageURL(384),
                            title: playlist.name,
                            subtitle: playlist.subtitle,
                            playCount: playlist.playCount,
                            titleLineLimit: Theme.Layout.shelfTitleLineLimit
                        ) {
                            playPlaylist(playlist.id)
                        }
                    }
                    .buttonStyle(.plain)
                    .playlistPreloadBreathing(for: destination)
                }
            }
        case .songs(let songs):
            Shelf(title: LocalizedStringKey(section.title),
                  rowHeight: Theme.Layout.cardSize + 46) {
                ForEach(songs) { track in
                    songCard(track, in: section)
                }
            }
        }
    }

    /// 歌曲卡：点一下就从这首歌开始播整个板块。
    private func songCard(_ track: Track, in section: HomeFeedSection) -> some View {
        let play = { player.play(tracks: section.songs, source: .none, startAt: track) }
        return RecommendationTrackCard(track: track, play: play) {
            VStack(alignment: .leading, spacing: 6) {
                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(384))
                    .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard,
                                                style: .continuous))
                Text(track.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(track.artistNames)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: Theme.Layout.cardSize, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("\(track.name) \(track.artistNames)"))
    }

    // MARK: - Feature cards

    private func featureCards(width: CGFloat, gap: CGFloat, shortcuts: [HomeSupplement]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: gap) {
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
                if shortcuts.contains(.daily) {
                    NavigationLink(value: Destination.recommendationSongs(.netease, roaming: false)) {
                        FeatureCard(
                            title: "每日推荐",
                            subtitle: "根据你的口味生成",
                            icon: "calendar",
                            gradient: Theme.brandCardColors(.netease),
                            dailyPlatform: .netease,
                            showsDate: true,
                            width: width
                        )
                    }
                    .buttonStyle(.plain)
                }

                if shortcuts.contains(.privateFM) {
                    Button {
                        player.startFM(platform: .netease)
                    } label: {
                        FeatureCard(
                            title: "私人漫游",
                            subtitle: "从喜欢的歌开始漫游",
                            icon: "wave.3.right.circle.fill",
                            gradient: Theme.brandCardColors(.netease),
                            width: width
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }

                if shortcuts.contains(.heartbeat) {
                    Button {
                        startHeartbeatMode()
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            subtitle: "你的红心歌曲和相似推荐",
                            icon: "heart.circle.fill",
                            gradient: [Color(red: 0.85, green: 0.19, blue: 0.41),
                                       Color(red: 0.98, green: 0.42, blue: 0.34)],
                            width: width
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
            }
            .padding(.vertical, 6)
        }
        .compatScrollClipDisabled()
        .shelfEdgeClip()
    }

    private func startHeartbeatMode() {
        guard let likedList = account.likedSongsPlaylist else { return }
        Task {
            guard let seed = account.likedTrackIDs.randomElement() else {
                ToastCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧", bundle: AppLanguage.bundle))
                return
            }
            do {
                let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用", bundle: AppLanguage.bundle))
                    return
                }
                player.play(tracks: tracks, source: .playlist(likedList.id),
                            context: .heartbeat)
                ToastCenter.shared.show(String(localized: "已开启心动模式", bundle: AppLanguage.bundle))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Cards

    private func playlistCard(_ playlist: PlaylistSummary) -> some View {
        let destination = Destination.recommendedPlaylist(playlist.id, .netease)
        return Button {
            openDestination(destination)
        } label: {
            CoverCardBody(
                coverURL: playlist.coverURL?.resizedImageURL(384),
                title: playlist.name,
                subtitle: playlist.copywriter,
                playCount: playlist.playCount,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
            ) {
                playPlaylist(playlist.id)
            }
        }
        .buttonStyle(.plain)
        .playlistPreloadBreathing(for: destination)
    }

    private func albumCard(_ album: AlbumSummary, size: CGFloat) -> some View {
        let destination = Destination.album(album.id)
        return Button {
            openDestination(destination)
        } label: {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.artistName,
                size: size,
                titleLineLimit: Theme.Layout.shelfTitleLineLimit
            ) {
                Task {
                    if let detail = try? await MusicAPI.album(id: album.id) {
                        player.play(tracks: detail.songs, source: .album(album.id),
                                    context: .album(id: album.id, name: album.name))
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .playlistPreloadBreathing(for: destination)
    }

    private func artistCard(_ artist: ArtistSummary, size: CGFloat) -> some View {
        NavigationLink(value: Destination.artist(artist.id)) {
            VStack(spacing: 10) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                Text(artist.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            #if os(iOS)
            .frame(width: size)
            #else
            .frame(width: 140)
            #endif
        }
        .buttonStyle(.plain)
    }

    private func toplistCard(_ toplist: ToplistItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(384))
                    .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                Text(toplist.updateFrequency ?? "")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(8)
            }
            .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
            Text(toplist.name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: Theme.Layout.cardSize, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func playPlaylist(_ id: Int) {
        let intent = player.beginPlaybackIntent()
        let owner = account.authenticatedAccountID
        Task {
            guard let detail = try? await MusicAPI.playlistDetail(id: id, sourcePlatform: .netease) else { return }
            guard player.isCurrentPlaybackIntent(intent), owner == account.authenticatedAccountID else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500)), sourcePlatform: .netease))?.songs ?? []
            }
            guard player.isCurrentPlaybackIntent(intent), owner == account.authenticatedAccountID else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        origin: .playlist(detail.playlist, platform: .netease),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

// MARK: - Two-column landscape

/// 推荐页横屏分栏时该栏要渲染哪些板块。
enum HomeColumn: Equatable {
    case left, right, all
}

// MARK: - Feature card

struct FeatureCard: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let icon: String
    var gradient: [Color] = [Color(red: 0.75, green: 0.16, blue: 0.22),
                             Color(red: 0.95, green: 0.35, blue: 0.28)]
    var dailyPlatform: MusicPlatform?
    var showsDate = false
    @State private var artwork: PlatformImage?
    /// 卡片宽度。推荐页横屏时传入半栏内可分到的宽度，其余场合保持 230pt；
    /// 高度、内边距、圆角按 `width/230` 同比缩放，字号只按 `textK` 小幅收，
    /// 保证半屏里文字仍然读得清。
    var width: CGFloat = FeatureCard.designWidth

    static let designWidth: CGFloat = 230
    private static let designHeight: CGFloat = 132
    private var k: CGFloat { width / FeatureCard.designWidth }
    private var height: CGFloat { FeatureCard.designHeight * k }
    private var cornerRadius: CGFloat { Theme.Radius.large * min(1, k) }
    /// 字号缩放：卡片变小的时候文字只跟着收一点点（下限 0.8），
    /// 否则半屏里 15pt 标题会变成 9pt 看不清。
    private var textK: CGFloat { max(0.9, k) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.white.opacity(0.18), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 220)
            if let artwork {
                Image(platformImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
                    .overlay(LinearGradient(colors: [.black.opacity(0.12), .black.opacity(0.68)],
                                            startPoint: .top, endPoint: .bottom))
            }

            VStack(alignment: .leading, spacing: 3 * k) {
                ZStack {
                    Image(systemName: icon)
                        .font(.system(size: 22 * textK, weight: .medium))
                        .foregroundStyle(.white)
                    if showsDate {
                        Text("\(Calendar.current.component(.day, from: .now))")
                            .font(.system(size: 10 * textK, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(y: 3 * k)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(title)
                    .font(.system(size: 16 * textK, weight: .bold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.system(size: 12 * textK))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(14 * k)
            .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .task(id: dailyPlatform.map { RecommendationSongLists.scope(for: $0) }) {
            guard let platform = dailyPlatform else { return }
            let scope = RecommendationSongLists.scope(for: platform)
            artwork = nil
            if let first = try? await RecommendationSongLists.load(platform, roaming: false).tracks.first,
               let url = first.album.picUrl?.resizedImageURL(512) ?? first.platformSong?.coverURL {
                let image = await ImageCache.shared.image(for: url)
                guard !Task.isCancelled, scope == RecommendationSongLists.scope(for: platform) else { return }
                artwork = image
            }
        }
    }
}

/// Card body without its own Button wrapper (for use inside NavigationLink).
struct CoverCardBody: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var playCount: Int = 0
    var size: CGFloat = Theme.Layout.cardSize
    var titleLineLimit = 2
    var onPlay: (() -> Void)?

    @State private var isHovering = false
    @Environment(\.flexibleCardWidth) private var flexibleWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            artwork
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if playCount > 0 {
                        PlayCountBadge(count: playCount)
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let onPlay {
                        PlayOverlayButton(visible: isHovering, action: onPlay)
                            .padding(8)
                    }
                }

            Text(title)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(titleLineLimit)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
            }
        }
        .frame(maxWidth: flexibleWidth ? .infinity : size, alignment: .leading)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { isHovering = $0 }
        #endif
    }

    @ViewBuilder
    private var artwork: some View {
        if flexibleWidth {
            CachedAsyncImage(url: coverURL)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity)
        } else {
            CachedAsyncImage(url: coverURL)
                .frame(width: size, height: size)
        }
    }
}

#if os(iOS)
private struct IOS16HomeLayoutSizeKey: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}
#endif
