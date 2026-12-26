import SwiftUI

// MARK: - Shared Helpers & Section Keys

enum ExtraHomeSectionKey {
    // Qishui
    static let qishuiListeningModes = "qishuiListeningModes"
    static let qishuiRadios = "qishuiRadios"
    // Kugou
    static let kugouTrending = "kugouTrending"
    static let kugouForYou = "kugouForYou"
    static let kugouNewSongs = "kugouNewSongs"
    static let kugouHiddenGems = "kugouHiddenGems"
    // Bodian
    static let bodianEncounterSongs = "bodianEncounterSongs"
    static let bodianSimilarSongs = "bodianSimilarSongs"
    static let bodianPersonalPlaylists = "bodianPersonalPlaylists"
    static let bodianTreasurePlaylists = "bodianTreasurePlaylists"
    static let bodianThemePlaylists = "bodianThemePlaylists"
}

/// 探索页各分类货架的内存缓存（按账号 scope + 平台 + 分类隔离）。
/// 避免 `LazyVStack` 滚出视口回收子视图后，滑回来重复触发 `.task` 重新拉取导致闪烁/刷新。
@MainActor
final class ExtraExploreCache: ObservableObject {
    static let shared = ExtraExploreCache()

    struct Entry {
        var playlists: [PlaylistSummary]
        var exposureIDs: [UInt64] = []
        var hasMore: Bool = false
        var fetchedAt: Date
    }

    @Published private(set) var entries: [String: Entry] = [:]
    private var inFlight: Set<String> = []

    func key(platform: MusicPlatform, category: String) -> String {
        "\(platform.rawValue):\(ProviderPlatformOverride.homeScope(for: platform)):\(category)"
    }

    func entry(platform: MusicPlatform, category: String) -> Entry? {
        entries[key(platform: platform, category: category)]
    }

    func isFresh(platform: MusicPlatform, category: String, ttl: TimeInterval = 900) -> Bool {
        guard let e = entry(platform: platform, category: category), !e.playlists.isEmpty else { return false }
        return Date().timeIntervalSince(e.fetchedAt) < ttl
    }

    func begin(_ key: String) -> Bool {
        inFlight.insert(key).inserted
    }

    func end(_ key: String) {
        inFlight.remove(key)
    }

    func store(platform: MusicPlatform, category: String, playlists: [PlaylistSummary],
               exposureIDs: [UInt64] = [], hasMore: Bool = false) {
        entries[key(platform: platform, category: category)] = Entry(
            playlists: playlists,
            exposureIDs: exposureIDs,
            hasMore: hasMore,
            fetchedAt: Date()
        )
    }

    func clear(platform: MusicPlatform) {
        let prefix = "\(platform.rawValue):"
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
    }
}

// MARK: - 汽水音乐（推荐页 + 探索页）

@MainActor
final class QishuiHomeViewModel: ObservableObject {
    static let shared = QishuiHomeViewModel()

    @Published var scenes: [QishuiListeningScene] = QishuiListeningScene.preferences
    @Published var scenesError: String?
    @Published var isLoadingScenes = false

    @Published var toplists: [ToplistItem] = []
    @Published var toplistsError: String?
    @Published var isLoadingToplists = false

    @Published var radios: [PlaylistSummary] = []
    @Published var radiosError: String?
    @Published var isLoadingRadios = false


    private var loadedScope: String?
    private var fetchedAt: Date?

    func load(scope: String?, force: Bool = false) async {
        if scope != loadedScope {
            loadedScope = scope
            scenes = QishuiListeningScene.preferences
            toplists = []
            radios = []
            scenesError = nil
            toplistsError = nil
            radiosError = nil
            fetchedAt = nil
        }
        if !force, let fetchedAt, Date().timeIntervalSince(fetchedAt) < 900,
           !toplists.isEmpty || !radios.isEmpty {
            return
        }
        async let s: Void = loadScenes()
        async let t: Void = loadToplists()
        async let r: Void = loadRadios()
        _ = await (s, t, r)
        fetchedAt = Date()
    }

    func loadScenes() async {
        guard ProviderPlatformOverride.effectiveActive == .qishui else { return }
        isLoadingScenes = true
        scenesError = nil
        defer { isLoadingScenes = false }
        do {
            let list = try await ExtraPlatformRouter.shared.qishuiListeningScenes()
            if !list.isEmpty { scenes = list }
        } catch {
            if !(error is CancellationError) { scenesError = error.localizedDescription }
        }
    }

    func loadToplists() async {
        guard ProviderPlatformOverride.effectiveActive == .qishui else { return }
        isLoadingToplists = true
        toplistsError = nil
        defer { isLoadingToplists = false }
        do {
            toplists = try await ExtraPlatformRouter.shared.toplists()
        } catch {
            if !(error is CancellationError) { toplistsError = error.localizedDescription }
        }
    }

    func loadRadios() async {
        guard ProviderPlatformOverride.effectiveActive == .qishui else { return }
        isLoadingRadios = true
        radiosError = nil
        defer { isLoadingRadios = false }
        do {
            radios = try await ExtraPlatformRouter.shared.qishuiDiscoveryRadios()
        } catch {
            if !(error is CancellationError) { radiosError = error.localizedDescription }
        }
    }


}

struct QishuiHomeView: View {
    @Environment(\.openDestination) private var openDestination
    /// 内嵌模式：作为「多平台推荐」板块显示时，不自己套 ScrollView 与导航标题。
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var model = QishuiHomeViewModel.shared
    /// 当前平台自己的推荐页也用同一个可折叠标题。
    @State private var feedCollapsed = false
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    /// 只有还开着别的平台时，才需要给自己的推荐页加标题来区分。
    private var showsMultiPlatformFeed: Bool { HomeFeedBlock.sanitized(homeFeedBlocks, active: .qishui).count > 1 }

    // 推荐页板块不再提供管理开关，固定全部展示。
    private func shows(_ key: String) -> Bool { true }

    /// 内嵌成「多平台推荐」板块时，以汽水音乐自己的身份拉首页数据。
    @MainActor private func asSelf<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: embedded ? .qishui : nil, body)
    }

    private var recommendationScope: String { ProviderPlatformOverride.homeScope(for: .qishui) }

    var body: some View {
        if embedded {
            homeContent
        } else if showsMultiPlatformFeed {
            // 多平台形态：推荐页就是按设置顺序排的块列表，当前平台也是其中一块。
            HomeFeedBlocksShelf()
        } else {
            ScrollView { homeContent }
                .navigationTitle("推荐")
        }
    }

    private var homeContent: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if shows(ExtraHomeSectionKey.qishuiListeningModes) {
                    listeningModesSection
                }
                if shows(HomeFeedSlot.charts.rawValue) {
                    toplistsSection
                }
                if shows(ExtraHomeSectionKey.qishuiRadios) {
                    radiosSection
                }
                if !embedded { PlayerClearanceSpacer() }
            }
        .padding(.top, embedded ? 0 : 12)
        .task(id: recommendationScope) {
            await asSelf { await model.load(scope: recommendationScope) }
        }
    }

    private var listeningModesSection: some View {
        let scenes = model.scenes.isEmpty ? QishuiListeningScene.preferences : model.scenes
        let rows = 4
        let columns = max(1, (scenes.count + rows - 1) / rows)
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "听歌模式")
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(0..<columns, id: \.self) { column in
                        VStack(spacing: 10) {
                            ForEach(scenes.dropFirst(column * rows).prefix(rows)) { scene in
                                ListeningModeCard(
                                    title: scene.title,
                                    mode: scene.mode,
                                    icon: modeIcon(for: scene.mode),
                                    status: modeStatus(of: scene)
                                ) {
                                    player.startFM(platform: .qishui, scene: scene)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
            #if os(macOS)
            .task {
                if modeIcons.isEmpty {
                    modeIcons = await ListeningModeIcons.thumbnails.value
                }
            }
            #endif

            if let error = model.scenesError {
                HStack(spacing: 10) {
                    Text(error).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Button("重试") { Task { await asSelf { await model.loadScenes() } } }
                        .font(.footnote.weight(.medium))
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    #if os(macOS)
    @State private var modeIcons: [String: CGImage] = [:]
    #endif

    private func modeIcon(for mode: String) -> Image {
        #if os(macOS)
        ListeningModeIcons.image(for: mode, in: modeIcons)
        #else
        ListeningModeIcons.image(for: mode)
        #endif
    }

    private func modeStatus(of scene: QishuiListeningScene) -> ListeningModeCard.Status {
        if player.isFMMode, player.activeQishuiScene?.mode == scene.mode {
            return player.isBuffering ? .loading : .current(isPlaying: player.isPlaying)
        }
        return .idle
    }

    private var toplistsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "排行榜")
                .padding(.horizontal, Theme.Layout.contentInset)

            if model.isLoadingToplists && model.toplists.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            } else if let error = model.toplistsError, model.toplists.isEmpty {
                ErrorStateView(message: error) { Task { await asSelf { await model.loadToplists() } } }
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if !model.toplists.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(model.toplists) { item in
                            let destination = Destination.recommendedPlaylist(item.id, .qishui, chart: true)
                            Button {
                                openDestination(destination)
                            } label: {
                                ExtraCoverCard(
                                    coverURL: item.coverImgUrl?.resizedImageURL(640),
                                    title: item.name,
                                    subtitle: item.updateFrequency
                                ) {
                                    ExtraDiscoveryPlayback.playPlaylist(item.id, player: player, sourcePlatform: .qishui)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, 6)
                }
                .compatScrollClipDisabled()
                .shelfEdgeClip()
            }
        }
    }

    private var radiosSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "精选电台")
                .padding(.horizontal, Theme.Layout.contentInset)

            if model.isLoadingRadios && model.radios.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            } else if let error = model.radiosError, model.radios.isEmpty {
                ErrorStateView(message: error) { Task { await asSelf { await model.loadRadios() } } }
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if model.radios.isEmpty {
                Text("暂无精选电台")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(model.radios) { radio in
                            let destination = Destination.recommendedPlaylist(radio.id, .qishui)
                            Button {
                                openDestination(destination)
                            } label: {
                                ExtraCoverCard(
                                    coverURL: radio.coverURL?.resizedImageURL(640),
                                    title: radio.name,
                                    subtitle: radio.creator?.nickname
                                ) {
                                    ExtraDiscoveryPlayback.playPlaylist(radio.id, player: player, sourcePlatform: .qishui)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, 6)
                }
                .compatScrollClipDisabled()
                .shelfEdgeClip()
            }
        }
    }
}

// MARK: - 酷狗音乐（推荐页 + 探索页，对齐 Coda）

@MainActor
final class KugouHomeViewModel: ObservableObject {
    static let shared = KugouHomeViewModel()

    @Published var data = ExtraPlatformRouter.KugouHomeData()
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var loadedScope: String?
    private var fetchedAt: Date?

    func load(scope: String?, force: Bool = false) async {
        if scope != loadedScope {
            loadedScope = scope
            data = .init()
            errorMessage = nil
            fetchedAt = nil
        }
        if !force, let fetchedAt, Date().timeIntervalSince(fetchedAt) < 900,
           !data.playlists.isEmpty || !data.toplists.isEmpty {
            return
        }
        guard ProviderPlatformOverride.effectiveActive == .kugou else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            data = try await ExtraPlatformRouter.shared.kugouHomeDiscovery()
            fetchedAt = Date()
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
        }
    }
}

struct KugouHomeView: View {
    /// 内嵌模式：作为「多平台推荐」板块显示时，不自己套 ScrollView 与导航标题。
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var model = KugouHomeViewModel.shared
    /// 当前平台自己的推荐页也用同一个可折叠标题。
    @State private var feedCollapsed = false
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    /// 只有还开着别的平台时，才需要给自己的推荐页加标题来区分。
    private var showsMultiPlatformFeed: Bool { HomeFeedBlock.sanitized(homeFeedBlocks, active: .kugou).count > 1 }

    private func shows(_ key: String) -> Bool { true }

    /// 内嵌成「多平台推荐」板块时，以酷狗音乐自己的身份拉首页数据。
    @MainActor private func asSelf<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: embedded ? .kugou : nil, body)
    }

    private var recommendationScope: String { ProviderPlatformOverride.homeScope(for: .kugou) }

    var body: some View {
        if embedded {
            homeContent
        } else if showsMultiPlatformFeed {
            // 多平台形态：推荐页就是按设置顺序排的块列表，当前平台也是其中一块。
            HomeFeedBlocksShelf()
        } else {
            ScrollView { homeContent }
                .navigationTitle("推荐")
        }
    }

    private var homeContent: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if shows(HomeSupplement.daily.rawValue) || shows(HomeSupplement.privateFM.rawValue) {
                    ExtraFeatureShortcutsRow(
                        platform: .kugou,
                        showsDaily: shows(HomeSupplement.daily.rawValue),
                        showsFM: shows(HomeSupplement.privateFM.rawValue)
                    )
                }

                if model.isLoading && model.data.playlists.isEmpty && model.data.toplists.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = model.errorMessage, model.data.playlists.isEmpty && model.data.toplists.isEmpty {
                    ErrorStateView(message: error) {
                        Task { await asSelf { await model.load(scope: recommendationScope, force: true) } }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    if shows(ExtraHomeSectionKey.kugouTrending), !model.data.trending.isEmpty {
                        ExtraSongShelf(title: "近期热播", tracks: model.data.trending)
                    }
                    if shows(ExtraHomeSectionKey.kugouForYou), !model.data.forYou.isEmpty {
                        ExtraSongShelf(title: "专属好歌", tracks: model.data.forYou)
                    }
                    if shows(ExtraHomeSectionKey.kugouNewSongs), !model.data.newSongs.isEmpty {
                        ExtraSongShelf(title: "新歌速递", tracks: model.data.newSongs)
                    }
                    if shows(ExtraHomeSectionKey.kugouHiddenGems), !model.data.hiddenGems.isEmpty {
                        ExtraSongShelf(title: "小众宝藏", tracks: model.data.hiddenGems)
                    }
                    if shows(HomeFeedSlot.charts.rawValue), !model.data.toplists.isEmpty {
                        ExtraToplistShelf(title: "排行榜", toplists: model.data.toplists, platform: .kugou)
                    }
                    if shows(HomeFeedSlot.recommendedPlaylists.rawValue), !model.data.playlists.isEmpty {
                        ExtraPlaylistShelf(title: "推荐歌单", playlists: model.data.playlists, platform: .kugou)
                    }
                    if shows(HomeSupplement.newAlbums.rawValue), !model.data.newAlbums.isEmpty {
                        ExtraAlbumShelf(title: "新碟上架", albums: model.data.newAlbums)
                    }
                    if shows(HomeSupplement.topArtists.rawValue), !model.data.topArtists.isEmpty {
                        ExtraArtistShelf(title: "推荐歌手", artists: model.data.topArtists)
                    }
                }
                if !embedded { PlayerClearanceSpacer() }
            }
        .padding(.top, embedded ? 0 : 12)
        .task(id: recommendationScope) {
            await asSelf { await model.load(scope: recommendationScope) }
        }
    }
}

struct KugouExploreView: View {
    @State private var selectedSort: KugouMusicAPI.PlaylistSort?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                ForEach(KugouMusicAPI.PlaylistSort.allCases, id: \.rawValue) { sort in
                    ExtraExploreShelf(platform: .kugou, category: sort.title, fetch: {
                        (try await ExtraPlatformRouter.shared.kugouExplorePlaylists(sort: sort), false)
                    }) {
                        selectedSort = sort
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle("探索")
        .navigationDestination(isPresented: Binding(
            get: { selectedSort != nil },
            set: { if !$0 { selectedSort = nil } }
        )) {
            if let sort = selectedSort {
                KugouExploreCategoryView(sort: sort)
            }
        }
    }
}

private struct ExtraExploreShelf: View {
    @Environment(\.openDestination) private var openDestination
    let platform: MusicPlatform
    let category: String
    let fetch: () async throws -> (playlists: [PlaylistSummary], hasMore: Bool)
    let onOpenAll: () -> Void
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cache = ExtraExploreCache.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var playlists: [PlaylistSummary] {
        cache.entry(platform: platform, category: category)?.playlists ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: LocalizedStringKey(category), action: onOpenAll, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            if playlists.isEmpty, errorMessage != nil {
                ErrorStateView(message: "暂未取得歌单") { Task { await load(force: true) } }
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if playlists.isEmpty && isLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            } else if !playlists.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(playlists) { playlist in
                            let destination = Destination.recommendedPlaylist(playlist.id, platform)
                            Button {
                                openDestination(destination)
                            } label: {
                                ExtraCoverCard(
                                    coverURL: playlist.coverURL?.resizedImageURL(640),
                                    title: playlist.name
                                ) {
                                    ExtraDiscoveryPlayback.playPlaylist(playlist.id, player: player, sourcePlatform: platform)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, 6)
                }
                .compatScrollClipDisabled()
                .shelfEdgeClip()
            }
        }
        .task(id: ProviderPlatformOverride.homeScope(for: platform)) {
            await load(force: false)
        }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await load(force: true) }
        }
        .onChange(of: dailyRefresh.homeRefreshToken) { _ in
            Task { await load(force: true) }
        }
    }

    private func load(force: Bool) async {
        if !force, cache.isFresh(platform: platform, category: category) { return }
        let k = cache.key(platform: platform, category: category)
        guard cache.begin(k) else { return }
        isLoading = true
        errorMessage = nil
        defer {
            isLoading = false
            cache.end(k)
        }
        do {
            let page = try await fetch()
            guard !Task.isCancelled, k == cache.key(platform: platform, category: category) else { return }
            cache.store(platform: platform, category: category, playlists: page.playlists, hasMore: page.hasMore)
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
        }
    }
}

private struct KugouExploreCategoryView: View {
    let sort: KugouMusicAPI.PlaylistSort
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @State private var playlists: [PlaylistSummary] = []
    @State private var isLoading = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                CardGrid {
                    ForEach(playlists) { playlist in
                        let destination = Destination.recommendedPlaylist(playlist.id, .kugou)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: playlist.coverURL?.resizedImageURL(640),
                                title: playlist.name
                            ) {
                                ExtraDiscoveryPlayback.playPlaylist(playlist.id, player: player, sourcePlatform: .kugou)
                            }
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle(sort.title)
        .task {
            if playlists.isEmpty {
                isLoading = true
                playlists = (try? await ExtraPlatformRouter.shared.kugouExplorePlaylists(sort: sort)) ?? []
                isLoading = false
            }
        }
    }
}

// MARK: - 波点音乐（推荐页 + 探索页，对齐 Coda）

@MainActor
final class BodianHomeViewModel: ObservableObject {
    static let shared = BodianHomeViewModel()

    @Published var data = ExtraPlatformRouter.BodianHomeData()
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var loadedScope: String?
    private var fetchedAt: Date?

    func load(scope: String?, force: Bool = false) async {
        if scope != loadedScope {
            loadedScope = scope
            data = .init()
            errorMessage = nil
            fetchedAt = nil
        }
        if !force, let fetchedAt, Date().timeIntervalSince(fetchedAt) < 900,
           !data.toplists.isEmpty || !data.personalPlaylists.isEmpty || !data.encounterSongs.isEmpty {
            return
        }
        guard ProviderPlatformOverride.effectiveActive == .bodian else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            data = try await ExtraPlatformRouter.shared.bodianHomeDiscovery()
            fetchedAt = Date()
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
        }
    }
}

struct BodianHomeView: View {
    /// 内嵌模式：作为「多平台推荐」板块显示时，不自己套 ScrollView 与导航标题。
    private let embedded: Bool

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var model = BodianHomeViewModel.shared
    /// 当前平台自己的推荐页也用同一个可折叠标题。
    @State private var feedCollapsed = false
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    /// 只有还开着别的平台时，才需要给自己的推荐页加标题来区分。
    private var showsMultiPlatformFeed: Bool { HomeFeedBlock.sanitized(homeFeedBlocks, active: .bodian).count > 1 }

    private func shows(_ key: String) -> Bool { true }

    /// 内嵌成「多平台推荐」板块时，以波点音乐自己的身份拉首页数据。
    @MainActor private func asSelf<T>(_ body: () async throws -> T) async rethrows -> T {
        try await ProviderPlatformOverride.runHome(as: embedded ? .bodian : nil, body)
    }

    private var recommendationScope: String { ProviderPlatformOverride.homeScope(for: .bodian) }

    var body: some View {
        if embedded {
            homeContent
        } else if showsMultiPlatformFeed {
            // 多平台形态：推荐页就是按设置顺序排的块列表，当前平台也是其中一块。
            HomeFeedBlocksShelf()
        } else {
            ScrollView { homeContent }
                .navigationTitle("推荐")
        }
    }

    private var homeContent: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                if shows(HomeSupplement.daily.rawValue) || shows(HomeSupplement.privateFM.rawValue) {
                    ExtraFeatureShortcutsRow(
                        platform: .bodian,
                        showsDaily: shows(HomeSupplement.daily.rawValue),
                        showsFM: shows(HomeSupplement.privateFM.rawValue)
                    )
                }

                if model.isLoading && model.data.toplists.isEmpty && model.data.encounterSongs.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if let error = model.errorMessage, model.data.toplists.isEmpty && model.data.encounterSongs.isEmpty {
                    ErrorStateView(message: error) {
                        Task { await asSelf { await model.load(scope: recommendationScope, force: true) } }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    if shows(ExtraHomeSectionKey.bodianEncounterSongs), !model.data.encounterSongs.isEmpty {
                        ExtraSongShelf(title: "偶遇心动单曲", tracks: model.data.encounterSongs)
                    }
                    if shows(ExtraHomeSectionKey.bodianSimilarSongs), !model.data.similarSongs.isEmpty {
                        ExtraSongShelf(title: "心动收藏相似推荐", tracks: model.data.similarSongs)
                    }
                    if shows(HomeFeedSlot.charts.rawValue), !model.data.toplists.isEmpty {
                        ExtraToplistShelf(title: "排行榜", toplists: model.data.toplists, platform: .bodian)
                    }
                    if shows(ExtraHomeSectionKey.bodianPersonalPlaylists), !model.data.personalPlaylists.isEmpty {
                        ExtraPlaylistShelf(title: "个性化歌单", playlists: model.data.personalPlaylists, platform: .bodian)
                    }
                    if shows(ExtraHomeSectionKey.bodianTreasurePlaylists), !model.data.treasurePlaylists.isEmpty {
                        ExtraPlaylistShelf(title: "宝藏歌单库", playlists: model.data.treasurePlaylists, platform: .bodian)
                    }
                    if shows(ExtraHomeSectionKey.bodianThemePlaylists), !model.data.themePlaylists.isEmpty {
                        ExtraPlaylistShelf(title: "你的主题歌单", playlists: model.data.themePlaylists, platform: .bodian)
                    }
                }
                if !embedded { PlayerClearanceSpacer() }
            }
        .padding(.top, embedded ? 0 : 12)
        .task(id: recommendationScope) {
            await asSelf { await model.load(scope: recommendationScope) }
        }
    }
}

struct BodianExploreView: View {
    @State private var selectedCategory: String?

    private var categories: [String] {
        ["全部", "推荐歌单"] + BodianMusicAPI.playlistCategories.map(\.name)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                ForEach(categories, id: \.self) { category in
                    ExtraExploreShelf(platform: .bodian, category: category, fetch: {
                        try await ExtraPlatformRouter.shared.bodianExplorePlaylists(category: category, limit: 30, offset: 0)
                    }) {
                        selectedCategory = category
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle("探索")
        .navigationDestination(isPresented: Binding(
            get: { selectedCategory != nil },
            set: { if !$0 { selectedCategory = nil } }
        )) {
            if let category = selectedCategory {
                BodianExploreCategoryView(category: category)
            }
        }
    }
}

private struct BodianExploreCategoryView: View {
    let category: String
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @State private var playlists: [PlaylistSummary] = []
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var offset = 0

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                CardGrid {
                    ForEach(playlists) { playlist in
                        let destination = Destination.recommendedPlaylist(playlist.id, .bodian)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: playlist.coverURL?.resizedImageURL(640),
                                title: playlist.name
                            ) {
                                ExtraDiscoveryPlayback.playPlaylist(playlist.id, player: player, sourcePlatform: .bodian)
                            }
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)

                if isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
                } else if hasMore {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await loadMore() } }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle(LocalizedStringKey(category))
        .task {
            if playlists.isEmpty { await loadMore() }
        }
    }

    private func loadMore() async {
        guard !isLoading, hasMore else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await ExtraPlatformRouter.shared.bodianExplorePlaylists(category: category, limit: 30, offset: offset) {
            let existing = Set(playlists.map(\.id))
            let additions = page.playlists.filter { !existing.contains($0.id) }
            playlists += additions
            offset += 30
            hasMore = page.hasMore && !additions.isEmpty
        } else {
            hasMore = false
        }
    }
}

// MARK: - 汽水音乐「探索」页

@MainActor
final class QishuiExploreShelfModel: ObservableObject {
    @Published var playlists: [PlaylistSummary] = []
    @Published var isLoading = false
    @Published var hasMore = true
    @Published var errorMessage: String?

    private var exposureIDs: [UInt64] = []
    private var fetchedAt: Date?

    func refresh(force: Bool = false) async {
        if !force, let fetchedAt, Date().timeIntervalSince(fetchedAt) < 900, !playlists.isEmpty { return }
        exposureIDs = []
        hasMore = true
        await loadMore(reset: true)
    }

    func loadMore(reset: Bool = false) async {
        guard reset || (!isLoading && hasMore) else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let requestedExposure = reset ? [] : exposureIDs
        do {
            let page = try await ExtraPlatformRouter.shared.qishuiDiscoveryPlaylists(excluding: requestedExposure)
            let existing = reset ? Set<Int>() : Set(playlists.map(\.id))
            let additions = page.playlists.filter { !existing.contains($0.id) }
            playlists = (reset ? [] : playlists) + additions
            var seen = Set(requestedExposure)
            exposureIDs = requestedExposure + page.exposureIDs.filter { seen.insert($0).inserted }
            hasMore = page.hasMore && exposureIDs.count > requestedExposure.count && !additions.isEmpty
            fetchedAt = Date()
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
        }
    }
}

struct QishuiExploreView: View {
    @State private var selectedFullCategory: String?
    private let categories = ["全部", "推荐歌单"]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                ForEach(categories, id: \.self) { category in
                    QishuiExploreShelf(category: category) {
                        selectedFullCategory = category
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle("探索")
        .navigationDestination(isPresented: Binding(
            get: { selectedFullCategory != nil },
            set: { if !$0 { selectedFullCategory = nil } }
        )) {
            if let category = selectedFullCategory {
                QishuiExploreCategoryView(category: category)
            }
        }
    }
}

private struct QishuiExploreShelf: View {
    let category: String
    let onOpenAll: () -> Void
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var cache = ExtraExploreCache.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var entry: ExtraExploreCache.Entry? {
        cache.entry(platform: .qishui, category: category)
    }

    private var playlists: [PlaylistSummary] { entry?.playlists ?? [] }
    private var hasMore: Bool { entry?.hasMore ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: LocalizedStringKey(category), action: onOpenAll, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            if playlists.isEmpty, errorMessage != nil {
                ErrorStateView(message: "暂未取得歌单") { Task { await load(reset: true) } }
                    .padding(.horizontal, Theme.Layout.contentInset)
            } else if playlists.isEmpty && isLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 120)
            } else if playlists.isEmpty {
                Text("暂无歌单")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(playlists) { playlist in
                            let destination = Destination.recommendedPlaylist(playlist.id, .qishui)
                            Button {
                                openDestination(destination)
                            } label: {
                                ExtraCoverCard(
                                    coverURL: playlist.coverURL?.resizedImageURL(640),
                                    title: playlist.name
                                ) {
                                    ExtraDiscoveryPlayback.playPlaylist(playlist.id, player: player, sourcePlatform: .qishui)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                        }
                        if hasMore {
                            Button {
                                Task { await load(reset: false) }
                            } label: {
                                VStack(spacing: 8) {
                                    if isLoading { ProgressView() }
                                    else {
                                        Image(systemName: "arrow.right.circle").font(.title2)
                                        Text("加载更多").font(.caption)
                                    }
                                }
                                .foregroundStyle(.secondary)
                                .frame(width: 96, height: Theme.Layout.cardSize)
                                .background(.primary.opacity(0.05),
                                            in: RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, 6)
                }
                .compatScrollClipDisabled()
                .shelfEdgeClip()
            }
        }
        .task(id: ProviderPlatformOverride.homeScope(for: .qishui)) {
            if !cache.isFresh(platform: .qishui, category: category) {
                await load(reset: true)
            }
        }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await load(reset: true) }
        }
        .onChange(of: dailyRefresh.homeRefreshToken) { _ in
            Task { await load(reset: true) }
        }
    }

    private func load(reset: Bool) async {
        guard reset || (!isLoading && hasMore) else { return }
        let k = cache.key(platform: .qishui, category: category)
        guard cache.begin(k) else { return }
        isLoading = true
        errorMessage = nil
        defer {
            isLoading = false
            cache.end(k)
        }
        let requestedExposure = reset ? [] : (entry?.exposureIDs ?? [])
        do {
            let page = try await ExtraPlatformRouter.shared.qishuiDiscoveryPlaylists(excluding: requestedExposure)
            guard !Task.isCancelled, k == cache.key(platform: .qishui, category: category) else { return }
            let prev = reset ? [] : playlists
            let existing = Set(prev.map(\.id))
            let additions = page.playlists.filter { !existing.contains($0.id) }
            var seen = Set(requestedExposure)
            let nextExposure = requestedExposure + page.exposureIDs.filter { seen.insert($0).inserted }
            let nextMore = page.hasMore && nextExposure.count > requestedExposure.count && !additions.isEmpty
            cache.store(platform: .qishui, category: category, playlists: prev + additions,
                        exposureIDs: nextExposure, hasMore: nextMore)
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
        }
    }
}

private struct QishuiExploreCategoryView: View {
    let category: String
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    @StateObject private var model = QishuiExploreShelfModel()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if model.errorMessage != nil, model.playlists.isEmpty {
                    ErrorStateView(message: "暂未取得歌单") { Task { await model.refresh(force: true) } }
                }
                CardGrid {
                    ForEach(model.playlists) { playlist in
                        let destination = Destination.recommendedPlaylist(playlist.id, .qishui)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: playlist.coverURL?.resizedImageURL(640),
                                title: playlist.name
                            ) {
                                ExtraDiscoveryPlayback.playPlaylist(playlist.id, player: player, sourcePlatform: .qishui)
                            }
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)

                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 16)
                } else if model.hasMore && model.errorMessage == nil {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await model.loadMore() } }
                } else if model.playlists.isEmpty && model.errorMessage == nil {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单").padding(.vertical, 40)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, 12)
        }
        .navigationTitle(LocalizedStringKey(category))
        .task { await model.refresh() }
    }
}

// MARK: - Shared Shelf & Card Components

private enum ExtraDiscoveryPlayback {
    @MainActor
    static func playPlaylist(_ id: Int, player: PlayerService, sourcePlatform: MusicPlatform, chart: Bool = false) {
        Task {
            guard let detail = try? await MusicAPI.playlistDetail(id: id, sourcePlatform: sourcePlatform) else { return }
            let tracks = detail.playlist.tracks
            guard !tracks.isEmpty else { return }
            player.play(tracks: tracks, source: .playlist(id),
                        origin: .playlist(detail.playlist, platform: sourcePlatform, chart: chart),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

private struct ExtraFeatureShortcutsRow: View {
    let platform: MusicPlatform
    let showsDaily: Bool
    let showsFM: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 16) {
                if showsDaily {
                    NavigationLink(value: Destination.recommendationSongs(platform, roaming: false)) {
                        FeatureCard(
                            title: "每日推荐",
                            subtitle: "符合你口味的新鲜好歌",
                            icon: "calendar.circle.fill",
                            gradient: Theme.brandCardColors(platform),
                            dailyPlatform: platform
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
                if showsFM {
                    Button {
                        PlayerService.shared.startFM(platform: platform)
                    } label: {
                        FeatureCard(
                            title: "私人漫游",
                            subtitle: "根据你的口味漫游好音乐",
                            icon: "wave.3.right.circle.fill",
                            gradient: Theme.brandCardColors(platform)
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.vertical, 4)
        }
    }
}

private struct ExtraSongShelf: View {
    let title: LocalizedStringKey
    let tracks: [Track]
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        let columns = stride(from: 0, to: min(tracks.count, 18), by: 3).map {
            Array(tracks[$0..<min($0 + 3, min(tracks.count, 18))])
        }
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(group) { track in
                                let play = { player.play(tracks: tracks, source: .none, startAt: track) }
                                RecommendationTrackCard(track: track, play: play) {
                                    HStack(spacing: 12) {
                                        CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(240))
                                            .frame(width: 52, height: 52)
                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(track.name)
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(track.artistNames)
                                                .font(.system(size: 13))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .frame(width: 268, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }
}

private struct ExtraToplistShelf: View {
    let title: LocalizedStringKey
    let toplists: [ToplistItem]
    let platform: MusicPlatform
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(toplists) { item in
                        let destination = Destination.recommendedPlaylist(item.id, platform, chart: true)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: item.coverImgUrl?.resizedImageURL(640),
                                title: item.name
                            ) {
                                ExtraDiscoveryPlayback.playPlaylist(item.id, player: player, sourcePlatform: platform, chart: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 6)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
        }
    }
}

private struct ExtraPlaylistShelf: View {
    let title: LocalizedStringKey
    let playlists: [PlaylistSummary]
    let platform: MusicPlatform
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(playlists) { item in
                        let destination = Destination.recommendedPlaylist(item.id, platform)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: item.coverURL?.resizedImageURL(640),
                                title: item.name
                            ) {
                                ExtraDiscoveryPlayback.playPlaylist(item.id, player: player, sourcePlatform: platform)
                            }
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 6)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
        }
    }
}

private struct ExtraAlbumShelf: View {
    let title: LocalizedStringKey
    let albums: [AlbumSummary]
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        let destination = Destination.album(album.id)
                        Button {
                            openDestination(destination)
                        } label: {
                            ExtraCoverCard(
                                coverURL: album.picUrl?.resizedImageURL(640),
                                title: album.name,
                                subtitle: album.artistName
                            )
                        }
                        .buttonStyle(.plain)
                        .playlistPreloadBreathing(for: destination)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 6)
            }
            .compatScrollClipDisabled()
            .shelfEdgeClip()
        }
    }
}

private struct ExtraArtistShelf: View {
    let title: LocalizedStringKey
    let artists: [ArtistSummary]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title, titleFont: .system(size: 23, weight: .semibold))
                .padding(.horizontal, Theme.Layout.contentInset)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(artists) { artist in
                        NavigationLink(value: Destination.artist(artist.id)) {
                            VStack(spacing: 8) {
                                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(384))
                                    .frame(width: 108, height: 108)
                                    .clipShape(Circle())
                                Text(artist.name)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }
}

private struct ExtraCoverCard: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var size: CGFloat = Theme.Layout.cardSize
    var onPlay: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                CachedAsyncImage(url: coverURL)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    )
                if let onPlay {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
            }
            .frame(width: size, height: size)

            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
    }
}
