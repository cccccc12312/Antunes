import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    struct HotSearchMeta: Equatable {
        let coverURL: String?
        let title: String?
        let artist: String?
        var track: Track? = nil
        var isArtist = false
    }

    var query: String
    @Published var tab: Tab = .all
    @Published var scope: SearchScope
    @Published var hotSearchPlatform: MusicPlatform
    @Published var hotWordsByPlatform: [MusicPlatform: [String]] = [:]
    @Published var hotMetaByKey: [String: HotSearchMeta] = [:]
    @Published private(set) var hotLoadingPlatform: MusicPlatform?
    @Published private(set) var hotFailedPlatforms: Set<MusicPlatform> = []
    private var hotFetchedAt: [MusicPlatform: Date] = [:]
    private var hotCoverChecked: Set<String> = []
    private var hotCoverTask: Task<Void, Never>?
    @Published var songs: [Track] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    @Published var qqArtists: [QQMusicAuth.ArtistSummary] = []
    @Published var qqAlbums: [QQMusicAuth.AlbumSummary] = []
    @Published var qqPlaylists: [QQMusicAuth.PlaylistSummary] = []
    @Published var aggArtists: [AggregatedArtist] = []
    @Published var aggAlbums: [AggregatedAlbum] = []
    @Published var aggPlaylists: [AggregatedPlaylist] = []
    @Published var loadedTabs: Set<Tab> = []
    @Published private var loadingTabs: Set<Tab> = []
    @Published private(set) var failedTabs: Set<Tab> = []
    private var hasUserSelectedPlatform = false
    /// Bumped on every query or platform change so responses to an older request are dropped.
    private var generation = 0
    private var requests: [Tab: UUID] = [:]

    var isLoading: Bool { loadingTabs.contains(tab) }

    init(query: String, platform: MusicPlatform) {
        self.query = query
        // 搜索默认聚合，热榜仍跟随账号。此状态不落盘，回滚时恢复按平台初始化。
        self.scope = .aggregate
        self.hotSearchPlatform = platform
    }

    @Published private(set) var pendingHotKey: String?
    private var hotSelectionID = UUID()

    func playHot(_ word: String, onSearch: @escaping () -> Void) async {
        let platform = hotSearchPlatform
        let key = hotCoverKey(platform, word)
        guard pendingHotKey != key else { return }
        let player = PlayerService.shared
        let intent = player.beginPlaybackIntent()
        let selection = UUID()
        hotSelectionID = selection
        pendingHotKey = key
        defer { if hotSelectionID == selection { pendingHotKey = nil } }
        var meta = hotMetaByKey[key]
        if meta?.track == nil && !hotCoverChecked.contains(key) {
            meta = await Self.fetchHotMeta(for: platform, word: word)
        }
        guard !Task.isCancelled, player.isCurrentPlaybackIntent(intent),
              pendingHotKey == key, platform == hotSearchPlatform,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let track = meta?.track else { onSearch(); return }
        hotMetaByKey[key] = meta
        player.play(tracks: [track], source: .none)
    }

    func cancelHotSelection() { pendingHotKey = nil }

    private static let hotLimit = 30

    private static func isValidHotWord(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 40 else { return false }
        return text.range(of: "^(?:20\\d{12}[0-9A-Fa-f]{6,}|[0-9A-Fa-f]{20,}|\\d{12,})$", options: .regularExpression) == nil
    }

    func hotCoverKey(_ platform: MusicPlatform, _ word: String) -> String {
        "\(platform.rawValue):\(word)"
    }

    func selectHotPlatform(_ newPlatform: MusicPlatform) {
        cancelHotSelection()
        hotSearchPlatform = newPlatform
        Task { await loadHotSearch(for: newPlatform) }
    }

    func loadHotSearch(for target: MusicPlatform, force: Bool = false) async {
        if !force, let cached = hotWordsByPlatform[target], cached.count >= Self.hotLimit,
           let at = hotFetchedAt[target], Date().timeIntervalSince(at) < 600 {
            loadHotCovers(for: target, words: cached)
            return
        }
        guard hotLoadingPlatform != target else { return }
        hotFailedPlatforms.remove(target)
        hotLoadingPlatform = target
        defer {
            if hotLoadingPlatform == target { hotLoadingPlatform = nil }
        }
        let fetched: [String]
        do {
            switch target {
            case .netease:
                fetched = try await MusicAPI.hotSearchWords(limit: Self.hotLimit)
            case .qq:
                let hot = await QQMusicAuth.shared.hotSearchWords(limit: Self.hotLimit)
                guard !Task.isCancelled else { return }
                fetched = hot.words
                for word in fetched {
                    let key = hotCoverKey(target, word)
                    if force { hotCoverChecked.remove(key) }
                    if let cover = hot.covers[word], hotMetaByKey[key]?.coverURL?.isEmpty != false {
                        hotMetaByKey[key] = HotSearchMeta(coverURL: cover, title: word, artist: nil,
                                                         track: hotMetaByKey[key]?.track)
                    }
                }
            case .kugou, .qishui, .bodian:
                fetched = try await ExtraPlatformRouter.shared.hotSearchWords(for: target, limit: Self.hotLimit)
            }
        } catch {
            fetched = []
        }
        guard !Task.isCancelled else { return }
        var seen = Set<String>()
        var words: [String] = []
        for raw in fetched where words.count < Self.hotLimit {
            let w = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidHotWord(w), seen.insert(w).inserted else { continue }
            words.append(w)
        }
        if words.count < Self.hotLimit,
           let chart = try? await MusicAPI.hotChartSongs(limit: 45, provider: .netease) {
            guard !Task.isCancelled else { return }
            for track in chart where words.count < Self.hotLimit {
                let w = track.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isValidHotWord(w), seen.insert(w).inserted else { continue }
                words.append(w)
                let pic = track.album.picUrl
                let artist = track.artistNames.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = hotCoverKey(target, w)
                if hotMetaByKey[key] == nil, (pic?.isEmpty == false || !artist.isEmpty) {
                    hotMetaByKey[key] = HotSearchMeta(coverURL: pic, title: w, artist: artist, track: track)
                    if pic?.isEmpty == false, !artist.isEmpty {
                        hotCoverChecked.insert(key)
                    }
                }
            }
        }
        if !words.isEmpty {
            hotWordsByPlatform[target] = words
            hotFetchedAt[target] = Date()
            loadHotCovers(for: target, words: words)
        } else {
            hotFailedPlatforms.insert(target)
        }
    }

    private func loadHotCovers(for target: MusicPlatform, words: [String]) {
        hotCoverTask?.cancel()
        let pending = words.filter { !hotCoverChecked.contains(hotCoverKey(target, $0)) }
        guard !pending.isEmpty else { return }
        hotCoverTask = Task { [weak self] in
            var index = 0
            await withTaskGroup(of: (String, HotSearchMeta?).self) { group in
                func enqueueNext() {
                    guard index < pending.count else { return }
                    let word = pending[index]
                    index += 1
                    group.addTask {
                        let meta = await Self.fetchHotMeta(for: target, word: word)
                        return (word, meta)
                    }
                }
                for _ in 0..<min(4, pending.count) { enqueueNext() }
                for await (word, meta) in group {
                    guard !Task.isCancelled else { break }
                    if let self {
                        let key = self.hotCoverKey(target, word)
                        if meta?.coverURL?.isEmpty == false { self.hotCoverChecked.insert(key) }
                        if let meta {
                            let existing = self.hotMetaByKey[key]
                            self.hotMetaByKey[key] = HotSearchMeta(
                                coverURL: (meta.coverURL?.isEmpty == false) ? meta.coverURL : existing?.coverURL,
                                title: (meta.title?.isEmpty == false) ? meta.title : existing?.title,
                                artist: (meta.artist?.isEmpty == false) ? meta.artist : existing?.artist,
                                track: existing?.track ?? meta.track,
                                isArtist: meta.isArtist && existing?.track == nil
                            )
                        }
                    }
                    enqueueNext()
                }
            }
        }
    }

    nonisolated private static func fetchHotMeta(for target: MusicPlatform, word: String) async -> HotSearchMeta? {
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
        }
        let key = normalized(word)
        guard !key.isEmpty else { return nil }
        var fallback: Track?
        var searched = Set<MusicPlatform>()
        for platform in [target, .netease, .qq] where searched.insert(platform).inserted {
            guard !Task.isCancelled else { return nil }
            let tracks: [Track]
            switch platform {
            case .netease:
                tracks = (try? await MusicAPI.search(word, type: .songs, limit: 8, useActivePlatform: false))?.songs ?? []
            case .qq:
                tracks = await QQMusicAuth.shared.searchSongs(query: word, limit: 8)
            default:
                tracks = (try? await ExtraPlatformRouter.shared.search(word, type: .songs, limit: 8, offset: 0, platform: platform))?.songs ?? []
            }
            let matches = tracks.filter {
                let title = normalized($0.name)
                let artist = normalized($0.artistNames)
                return !title.isEmpty && (title == key || title + artist == key || artist + title == key)
            }
            if fallback == nil { fallback = matches.first }
            if let song = fallback {
                if let cover = matches.first(where: {
                    let artist = normalized(song.artistNames)
                    let album = normalized(song.album.name)
                    return $0.album.picUrl?.isEmpty == false
                        && (song == $0 || (!artist.isEmpty && normalized($0.artistNames) == artist
                            && normalized($0.name) == normalized(song.name)
                            && (album.isEmpty || normalized($0.album.name) == album)))
                })?.album.picUrl {
                    return HotSearchMeta(coverURL: cover, title: song.name, artist: song.artistNames, track: song)
                }
                if target == .qq, platform == .qq, !Task.isCancelled,
                   !normalized(song.album.name).isEmpty, !normalized(song.artistNames).isEmpty {
                    let albums = await QQMusicAuth.shared.searchAlbums(query: song.album.name, limit: 5)
                    if let album = albums.first(where: {
                        normalized($0.name) == normalized(song.album.name)
                            && normalized($0.artistName) == normalized(song.artistNames) && !$0.coverURL.isEmpty
                    }) {
                        return HotSearchMeta(coverURL: album.coverURL, title: song.name, artist: song.artistNames, track: song)
                    }
                }
                continue
            }
            guard !Task.isCancelled else { return nil }
            let portrait: String?
            if platform == .qq {
                let artists = await QQMusicAuth.shared.searchArtists(query: word, limit: 5)
                portrait = artists.first { normalized($0.name) == key }?.coverURL
            } else {
                let artists: [ArtistSummary]
                if platform == .netease {
                    artists = (try? await MusicAPI.search(word, type: .artists, limit: 5, useActivePlatform: false))?.artists ?? []
                } else {
                    artists = (try? await ExtraPlatformRouter.shared.search(word, type: .artists, limit: 5, offset: 0, platform: platform))?.artists ?? []
                }
                portrait = artists.first { normalized($0.name) == key }?.picUrl
            }
            if let portrait, !portrait.isEmpty {
                return HotSearchMeta(coverURL: portrait, title: word, artist: nil, isArtist: true)
            }
            if target == .qq, platform == .qq, !Task.isCancelled {
                // An album keyword can have a cover without being a playable song.
                let albums = await QQMusicAuth.shared.searchAlbums(query: word, limit: 5)
                if let album = albums.first(where: {
                    let title = normalized($0.name)
                    let artist = normalized($0.artistName)
                    return !$0.coverURL.isEmpty && !title.isEmpty
                        && (title == key || title + artist == key || artist + title == key)
                }) {
                    return HotSearchMeta(coverURL: album.coverURL, title: word, artist: album.artistName)
                }
            }
        }
        return fallback.map { HotSearchMeta(coverURL: nil, title: $0.name, artist: $0.artistNames, track: $0) }
    }

    private func resetResults() {
        generation &+= 1
        requests.removeAll()
        loadedTabs.removeAll()
        loadingTabs.removeAll()
        failedTabs.removeAll()
        songs = []
        artists = []
        albums = []
        playlists = []
        qqArtists = []
        qqAlbums = []
        qqPlaylists = []
        aggArtists = []
        aggAlbums = []
        aggPlaylists = []
    }

    func setQuery(_ newQuery: String) {
        cancelHotSelection()
        guard newQuery != query else { return }
        query = newQuery
        resetResults()
    }

    func setScope(_ newScope: SearchScope) {
        hasUserSelectedPlatform = true
        guard newScope != scope else { return }
        scope = newScope
        if case .platform(let p) = newScope {
            hotSearchPlatform = p
        }
        resetResults()
    }

    func setPlatform(_ newPlatform: MusicPlatform) {
        setScope(.platform(newPlatform))
    }

    func syncDefaultPlatform(_ activePlatform: MusicPlatform) {
        let isEmptyQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !hasUserSelectedPlatform || isEmptyQuery else { return }
        hasUserSelectedPlatform = false
        hotSearchPlatform = activePlatform
        scope = .aggregate
        resetResults()
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !loadedTabs.contains(tab), !Task.isCancelled else { return }
        failedTabs.remove(tab)
        let requestGeneration = generation
        let targetScope = scope
        let request = UUID()
        requests[tab] = request
        loadingTabs.insert(tab)
        func isCurrent() -> Bool {
            generation == requestGeneration && scope == targetScope && requests[tab] == request && !Task.isCancelled
        }
        defer {
            if requests[tab] == request {
                requests[tab] = nil
                loadingTabs.remove(tab)
            }
        }

        if targetScope == .aggregate {
            let active = await MainActor.run { AccountStore.shared.activePlatform }
            let enabled = HomeFeedBlock.currentEnabledPlatforms(active: active)
            let priority = enabled.contains(active)
                ? [active] + enabled.filter { $0 != active }
                : enabled
            switch tab {
            case .all:
                async let s = AggregateSearchEngine.search(query: trimmed, kind: .songs, limit: 10, priorityOrder: priority)
                async let ar = AggregateSearchEngine.search(query: trimmed, kind: .artists, limit: 8, priorityOrder: priority)
                async let al = AggregateSearchEngine.search(query: trimmed, kind: .albums, limit: 8, priorityOrder: priority)
                async let p = AggregateSearchEngine.search(query: trimmed, kind: .playlists, limit: 8, priorityOrder: priority)
                let (sr, arr, alr, pr) = await (s, ar, al, p)
                guard isCurrent() else { return }
                songs = sr.songs
                aggArtists = arr.artists
                aggAlbums = alr.albums
                aggPlaylists = pr.playlists
            case .songs:
                let r = await AggregateSearchEngine.search(query: trimmed, kind: .songs, limit: 30, priorityOrder: priority)
                guard isCurrent() else { return }
                songs = r.songs
            case .artists:
                let r = await AggregateSearchEngine.search(query: trimmed, kind: .artists, limit: 20, priorityOrder: priority)
                guard isCurrent() else { return }
                aggArtists = r.artists
            case .albums:
                let r = await AggregateSearchEngine.search(query: trimmed, kind: .albums, limit: 20, priorityOrder: priority)
                guard isCurrent() else { return }
                aggAlbums = r.albums
            case .playlists:
                let r = await AggregateSearchEngine.search(query: trimmed, kind: .playlists, limit: 20, priorityOrder: priority)
                guard isCurrent() else { return }
                aggPlaylists = r.playlists
            }
            loadedTabs.insert(tab)
            return
        }

        guard case .platform(let targetPlatform) = targetScope else { return }

        if targetPlatform == .qq {
            let qq = QQMusicAuth.shared
            switch tab {
            case .all:
                async let s = qq.searchSongs(query: trimmed, limit: 12)
                async let ar = qq.searchArtists(query: trimmed, limit: 10)
                async let al = qq.searchAlbums(query: trimmed, limit: 10)
                async let p = qq.searchPlaylists(query: trimmed, limit: 10)
                let (songRes, artistRes, albumRes, playlistRes) = await (s, ar, al, p)
                guard isCurrent() else { return }
                songs = songRes
                qqArtists = artistRes
                qqAlbums = albumRes
                qqPlaylists = playlistRes
            case .songs:
                let res = await qq.searchSongs(query: trimmed, limit: 50)
                guard isCurrent() else { return }
                songs = res
            case .artists:
                let res = await qq.searchArtists(query: trimmed, limit: 30)
                guard isCurrent() else { return }
                qqArtists = res
            case .albums:
                let res = await qq.searchAlbums(query: trimmed, limit: 30)
                guard isCurrent() else { return }
                qqAlbums = res
            case .playlists:
                let res = await qq.searchPlaylists(query: trimmed, limit: 30)
                guard isCurrent() else { return }
                qqPlaylists = res
            }
            loadedTabs.insert(tab)
            return
        }

        func fetch(type: MusicAPI.SearchType, limit: Int) async -> MusicAPI.SearchResult? {
            if targetPlatform == .netease {
                return try? await MusicAPI.search(trimmed, type: type, limit: limit, useActivePlatform: false)
            }
            return try? await ExtraPlatformRouter.shared.search(trimmed, type: type, limit: limit, offset: 0, platform: targetPlatform)
        }

        // A failed request leaves the tab unloaded so submitting again retries
        // instead of keeping an empty result for this query.
        switch tab {
        case .all:
            async let songsTask = fetch(type: .songs, limit: 12)
            async let artistsTask = fetch(type: .artists, limit: 10)
            async let albumsTask = fetch(type: .albums, limit: 10)
            async let playlistsTask = fetch(type: .playlists, limit: 10)
            let (songResult, artistResult, albumResult, playlistResult) =
                await (songsTask, artistsTask, albumsTask, playlistsTask)
            guard isCurrent() else { return }
            if let songResult { songs = songResult.songs ?? [] }
            if let artistResult { artists = artistResult.artists ?? [] }
            if let albumResult { albums = albumResult.albums ?? [] }
            if let playlistResult { playlists = playlistResult.playlists ?? [] }
            if songResult == nil || artistResult == nil || albumResult == nil || playlistResult == nil {
                markFailed(tab)
            }
        case .songs:
            let result = await fetch(type: .songs, limit: 100)
            guard isCurrent() else { return }
            if let result { songs = result.songs ?? songs } else { markFailed(tab) }
        case .artists:
            let result = await fetch(type: .artists, limit: 50)
            guard isCurrent() else { return }
            if let result { artists = result.artists ?? artists } else { markFailed(tab) }
        case .albums:
            let result = await fetch(type: .albums, limit: 50)
            guard isCurrent() else { return }
            if let result { albums = result.albums ?? albums } else { markFailed(tab) }
        case .playlists:
            let result = await fetch(type: .playlists, limit: 50)
            guard isCurrent() else { return }
            if let result { playlists = result.playlists ?? playlists } else { markFailed(tab) }
        }
        if !failedTabs.contains(tab) { loadedTabs.insert(tab) }
    }

    private func markFailed(_ tab: Tab) {
        loadedTabs.remove(tab)
        if !Task.isCancelled { failedTabs.insert(tab) }
    }
}

struct SearchView: View {
    private struct LoadKey: Equatable {
        let tab: SearchViewModel.Tab
        let scope: SearchScope
    }

    @StateObject private var model: SearchViewModel
    @State private var searchText: String = ""
    @EnvironmentObject private var account: AccountStore
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""
    @AppStorage(HomeFeedBlock.orderKey) private var homeFeedOrder = HomeFeedBlock.defaultOrder
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @Environment(\.closeSearch) private var closeSearch
    #if os(iOS)
    @State private var recentSearches: [String] = []
    @State private var confirmClearHistory = false
    @State private var pendingHistory: Task<Void, Never>?
    private var historyKey: String? {
        account.offlineScope.map { "searchHistory.\($0)" }
    }
    #endif

    private var enabledPlatforms: [MusicPlatform] {
        HomeFeedBlock.enabledPlatforms(
            blocks: homeFeedBlocks,
            order: homeFeedOrder,
            active: account.activePlatform
        )
    }

    private func syncEnabledPlatforms() {
        let platforms = enabledPlatforms
        if case .platform(let current) = model.scope, !platforms.contains(current) {
            model.setScope(.aggregate)
        }
        if !platforms.contains(model.hotSearchPlatform) {
            let fallback = platforms.contains(account.activePlatform)
                ? account.activePlatform
                : (platforms.first ?? account.activePlatform)
            model.selectHotPlatform(fallback)
        }
    }
    #if os(iOS)
    @State private var recentSearches: [String] = []
    @State private var confirmClearHistory = false
    @State private var pendingHistory: Task<Void, Never>?
    private var historyKey: String? {
        account.offlineScope.map { "searchHistory.\($0)" }
    }
    #endif

    init(query: String) {
        _model = StateObject(wrappedValue: SearchViewModel(query: query, platform: AccountStore.shared.activePlatform))
        _searchText = State(initialValue: query)
    }

    var body: some View {
        searchContent
        #if os(iOS)
        // iPad enters SearchView from the sidebar, where the desktop window
        // toolbar search field is unavailable. On macOS, MainWindow owns the
        // only search field and navigates here with its submitted query.
        // Keep the field pinned under the title. The default drawer collapses
        // until the page scrolls, and the empty search page has nothing to
        // scroll, so the field stayed hidden on the iPhone Search tab.
        .appSearchable(text: $searchText, prompt: "搜索歌曲、歌手、专辑、歌单")
        .onAppear { reloadHistory() }
        .onDisappear { pendingHistory?.cancel() }
        .onChange(of: historyKey) { _ in
            pendingHistory?.cancel()
            confirmClearHistory = false
            reloadHistory()
        }
        .onSubmit(of: [.search, .text]) {
            pendingHistory?.cancel()
            rememberSearch(searchText)
            model.setQuery(searchText)
            Task { await model.load(tab: model.tab) }
        }
        .onChange(of: searchText) { newValue in
            model.setQuery(newValue)
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if searchText == newValue {
                    await model.load(tab: model.tab)
                }
            }
            pendingHistory?.cancel()
            guard let key = historyKey,
                  !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // 自动搜索时多等一会儿，避免把连续输入的中间片段记入历史。
            pendingHistory = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled, key == historyKey, searchText == newValue else { return }
                rememberSearch(newValue)
            }
        }
        #endif
        .navigationTitle(searchText.isEmpty ? "搜索" : String(localized: "搜索：\(searchText)"))
        #if os(iOS)
        .toolbar {
            GlassToolbarItem {
                Button {
                    closeSearch()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                }
                .accessibilityLabel("关闭搜索")
                .accessibilityIdentifier("search-close-button")
            }
        }
        #endif
        .onAppear {
            syncEnabledPlatforms()
        }
        .onChange(of: enabledPlatforms) { _ in
            syncEnabledPlatforms()
            if model.scope == .aggregate, !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { await model.load(tab: model.tab) }
            }
        }
        .onChange(of: account.activePlatform) { newPlatform in
            model.syncDefaultPlatform(newPlatform)
            syncEnabledPlatforms()
        }
        .task(id: LoadKey(tab: model.tab, scope: model.scope)) {
            await model.load(tab: model.tab)
        }
        .task(id: model.hotSearchPlatform) {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await model.loadHotSearch(for: model.hotSearchPlatform)
            }
        }
    }

    @ViewBuilder
    private var searchContent: some View {
        #if os(macOS)
        if model.tab == .songs, !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            TrackListScrollView(trackIDs: model.songs.map(\.id)) {
                VStack(spacing: 20) {
                    filterControls
                    resultStatus
                }
            } rows: { layout in
                TrackListView(tracks: model.songs, layout: layout)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            } footer: {
                PlayerClearanceSpacer()
            }
        } else {
            mixedResults.clipped()
        }
        #else
        mixedResults
        #endif
    }

    private var mixedResults: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    filterControls

                    if !currentEmpty { tabContent }
                    resultStatus
                } else {
                    emptySearchPrompt
                }
                PlayerClearanceSpacer()
            }
        }
    }

    private var filterControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            tabPicker
            platformPicker
        }
    }

    private var tabPicker: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 12)
    }

    private var platformPicker: some View {
        let scopes: [SearchScope] = [.aggregate] + enabledPlatforms.map { .platform($0) }
        return HStack(spacing: 5) {
            ForEach(scopes) { scopeItem in
                let selected = model.scope == scopeItem
                let activeFill: Color = switch scopeItem {
                case .aggregate: Theme.accent
                case .platform(let p): Theme.brandCardColors(p)[1]
                }
                Button {
                    model.setScope(scopeItem)
                } label: {
                    Text(scopeItem.title)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .foregroundStyle(selected ? .white : .secondary)
                        .background(
                            Capsule()
                                .fill(selected ? activeFill : Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    #if os(iOS)
    private func reloadHistory() {
        recentSearches = historyKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? []
    }

    private func rememberSearch(_ raw: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, let key = historyKey else { return }
        let old = UserDefaults.standard.stringArray(forKey: key) ?? []
        let others = old.filter { $0.caseInsensitiveCompare(word) != .orderedSame }
        let updated = [word] + Array(others.prefix(11))
        if updated != old { UserDefaults.standard.set(updated, forKey: key) }
        recentSearches = updated
    }

    private func removeHistory(_ word: String? = nil) {
        guard let key = historyKey else { return }
        if let word {
            recentSearches = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != word }
        } else {
            recentSearches = []
        }
        if recentSearches.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(recentSearches, forKey: key) }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("搜索历史", systemImage: "clock.arrow.circlepath")
                    .font(.headline)
                Spacer()
                Button("清空") { confirmClearHistory = true }
                    .font(.subheadline)
                    .confirmationDialog("清空当前账号的搜索历史？", isPresented: $confirmClearHistory, titleVisibility: .visible) {
                        Button("清空搜索历史", role: .destructive) { removeHistory() }
                        Button("取消", role: .cancel) {}
                    }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 8)], spacing: 8) {
                ForEach(recentSearches, id: \.self) { word in
                    HStack(spacing: 0) {
                        Button {
                            searchText = word
                            rememberSearch(word)
                            model.setQuery(word)
                            Task { await model.load(tab: model.tab) }
                        } label: {
                            Text(verbatim: word)
                                .font(.subheadline)
                                .lineLimit(1)
                                .padding(.leading, 14)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        Button { removeHistory(word) } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("删除搜索记录 \(word)")
                    }
                    .buttonStyle(.plain)
                    .appMaterial(.ultraThinMaterial, in: Capsule())
                }
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, 8)
    }
    #endif

    private var emptySearchPrompt: some View {
        let currentHot = model.hotWordsByPlatform[model.hotSearchPlatform] ?? []
        let loadingHot = model.hotLoadingPlatform == model.hotSearchPlatform
        let failedHot = model.hotFailedPlatforms.contains(model.hotSearchPlatform)
        return VStack(alignment: .leading, spacing: 14) {
            #if os(iOS)
            if !recentSearches.isEmpty { historySection }
            #endif
            HStack {
                Label("热门搜索", systemImage: "flame.fill")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    Task { await model.loadHotSearch(for: model.hotSearchPlatform, force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新热搜")
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 8)

            HStack(spacing: 6) {
                ForEach(enabledPlatforms) { item in
                    let selected = model.hotSearchPlatform == item
                    Button {
                        model.selectHotPlatform(item)
                    } label: {
                        Text(item.shortBadge)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .foregroundStyle(selected ? .white : .secondary)
                            .background(
                                Capsule()
                                    .fill(selected ? Theme.brandCardColors(item)[1] : Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            if loadingHot && currentHot.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else if currentHot.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text(failedHot ? "热搜加载失败" : "暂无该平台热搜")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("点击重试") {
                        Task { await model.loadHotSearch(for: model.hotSearchPlatform, force: true) }
                    }
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(Array(currentHot.enumerated()), id: \.offset) { idx, word in
                        let meta = model.hotMetaByKey[model.hotCoverKey(model.hotSearchPlatform, word)]
                        let coverURL = meta?.coverURL.flatMap { $0.resizedImageURL(128) }
                        let displayTitle = (meta?.title?.isEmpty == false ? meta?.title : nil) ?? word
                        let displayArtist = meta?.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let search: () -> Void = {
                            searchText = word
                            #if os(iOS)
                            rememberSearch(word)
                            #endif
                            model.setQuery(word)
                            Task { await model.load(tab: model.tab) }
                        }
                        Button {
                            Task { await model.playHot(word, onSearch: search) }
                        } label: {
                            HStack(spacing: 12) {
                                Text("\(idx + 1)")
                                    .font(.subheadline.weight(.bold).monospacedDigit())
                                    .foregroundStyle(idx < 3 ? Theme.brandCardColors(model.hotSearchPlatform)[1] : .secondary)
                                    .frame(width: 22, alignment: .center)
                                ZStack {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.primary.opacity(0.07))
                                    if let coverURL {
                                        CachedAsyncImage(url: coverURL)
                                            .aspectRatio(contentMode: .fill)
                                    } else {
                                        Image(systemName: "music.note")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(.secondary.opacity(0.6))
                                    }
                                }
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: meta?.isArtist == true ? 20 : 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(displayTitle)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !displayArtist.isEmpty {
                                        Text(displayArtist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                if model.pendingHotKey == model.hotCoverKey(model.hotSearchPlatform, word) {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: meta?.track == nil ? "magnifyingglass" : "play.fill")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.primary.opacity(0.045))
                            )
                        }
                        .buttonStyle(.plain)
                        .appContextMenu(word) {
                            Button(action: search) { Label("搜索关键词", systemImage: "magnifyingglass") }
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { model.cancelHotSelection() }
        .onAppear {
            Task { await model.loadHotSearch(for: model.hotSearchPlatform) }
        }
    }

    private var currentEmpty: Bool {
        if model.scope == .aggregate {
            switch model.tab {
            case .all: return model.songs.isEmpty && model.aggArtists.isEmpty
                && model.aggAlbums.isEmpty && model.aggPlaylists.isEmpty
            case .songs: return model.songs.isEmpty
            case .artists: return model.aggArtists.isEmpty
            case .albums: return model.aggAlbums.isEmpty
            case .playlists: return model.aggPlaylists.isEmpty
            }
        }
        if model.scope == .platform(.qq) {
            switch model.tab {
            case .all: return model.songs.isEmpty && model.qqArtists.isEmpty
                && model.qqAlbums.isEmpty && model.qqPlaylists.isEmpty
            case .songs: return model.songs.isEmpty
            case .artists: return model.qqArtists.isEmpty
            case .albums: return model.qqAlbums.isEmpty
            case .playlists: return model.qqPlaylists.isEmpty
            }
        }
        switch model.tab {
        case .all: return model.songs.isEmpty && model.artists.isEmpty
            && model.albums.isEmpty && model.playlists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private var resultStatus: some View {
        if model.failedTabs.contains(model.tab) {
            ErrorStateView(message: String(localized: "搜索失败，请重试")) {
                Task { await model.load(tab: model.tab) }
            }
        } else if currentEmpty {
            if model.isLoading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
            } else if model.loadedTabs.contains(model.tab) {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        if model.scope == .aggregate {
            renderTabContent(
                artists: model.aggArtists,
                albums: model.aggAlbums,
                playlists: model.aggPlaylists,
                artistView: aggArtistCards,
                albumView: aggAlbumCards,
                playlistView: aggPlaylistCards
            )
        } else if model.scope == .platform(.qq) {
            renderTabContent(
                artists: model.qqArtists,
                albums: model.qqAlbums,
                playlists: model.qqPlaylists,
                artistView: qqArtistCards,
                albumView: qqAlbumCards,
                playlistView: qqPlaylistCards
            )
        } else {
            renderTabContent(
                artists: model.artists,
                albums: model.albums,
                playlists: model.playlists,
                artistView: artistCards,
                albumView: albumCards,
                playlistView: playlistCards
            )
        }
    }

    @ViewBuilder
    private func renderTabContent<A, Al, P, AV: View, AlV: View, PV: View>(
        artists: [A],
        albums: [Al],
        playlists: [P],
        @ViewBuilder artistView: (ArraySlice<A>) -> AV,
        @ViewBuilder albumView: (ArraySlice<Al>) -> AlV,
        @ViewBuilder playlistView: (ArraySlice<P>) -> PV
    ) -> some View {
        switch model.tab {
        case .all:
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader(title: "单曲") { model.tab = .songs }
                        .padding(.horizontal, Theme.Layout.contentInset)
                    TrackListView(tracks: Array(model.songs.prefix(6)))
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
            if !artists.isEmpty {
                let pane = artistView(artists.prefix(8))
                Shelf(title: "歌手", seeAll: { model.tab = .artists }) { pane }
            }
            if !albums.isEmpty {
                let pane = albumView(albums.prefix(8))
                Shelf(title: "专辑", seeAll: { model.tab = .albums }) { pane }
            }
            if !playlists.isEmpty {
                let pane = playlistView(playlists.prefix(8))
                Shelf(title: "歌单", seeAll: { model.tab = .playlists }) { pane }
            }
        case .songs:
            TrackListView(tracks: model.songs)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        case .artists:
            let artistPane = artistView(artists[...])
            CardGrid(minWidth: 140) { artistPane }
                .padding(.horizontal, Theme.Layout.contentInset)
        case .albums:
            let albumPane = albumView(albums[...])
            CardGrid { albumPane }
                .padding(.horizontal, Theme.Layout.contentInset)
        case .playlists:
            let playlistPane = playlistView(playlists[...])
            CardGrid { playlistPane }
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func qqArtistCards(_ items: ArraySlice<QQMusicAuth.ArtistSummary>) -> some View {
        ForEach(items) { artist in
            NavigationLink {
                QQArtistDetailView(artist: artist)
            } label: {
                VStack(spacing: 10) {
                    CachedAsyncImage(url: URL(string: artist.coverURL))
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func qqAlbumCards(_ items: ArraySlice<QQMusicAuth.AlbumSummary>) -> some View {
        ForEach(items) { album in
            NavigationLink {
                QQAlbumDetailView(album: album)
            } label: {
                CoverCardBody(
                    coverURL: URL(string: album.coverURL),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func qqPlaylistCards(_ items: ArraySlice<QQMusicAuth.PlaylistSummary>) -> some View {
        ForEach(items) { item in
            NavigationLink {
                // 搜索结果来自公开目录，详情按只读方式读取，不作为当前账号的私人歌单缓存。
                QQPlaylistDetailView(playlist: item, publicRead: true)
            } label: {
                CoverCardBody(
                    coverURL: URL(string: item.coverURL),
                    title: item.name
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func aggArtistCards(_ items: ArraySlice<AggregatedArtist>) -> some View {
        ForEach(items) { artist in
            NavigationLink {
                switch artist {
                case .qq(let q): QQArtistDetailView(artist: q)
                case .standard(let s, _): ArtistDetailView(artistID: s.id)
                }
            } label: {
                VStack(spacing: 8) {
                    CachedAsyncImage(url: artist.coverURL)
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(artist.platform.shortBadge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func aggAlbumCards(_ items: ArraySlice<AggregatedAlbum>) -> some View {
        ForEach(items) { album in
            NavigationLink {
                switch album {
                case .qq(let q): QQAlbumDetailView(album: q)
                case .standard(let s, _): AlbumDetailView(albumID: s.id)
                }
            } label: {
                CoverCardBody(
                    coverURL: album.coverURL,
                    title: album.name,
                    subtitle: [album.artistName, album.platform.shortBadge].filter { !$0.isEmpty }.joined(separator: " · ")
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func aggPlaylistCards(_ items: ArraySlice<AggregatedPlaylist>) -> some View {
        ForEach(items) { item in
            NavigationLink {
                switch item {
                case .qq(let q): QQPlaylistDetailView(playlist: q, publicRead: true)
                case .standard(let s, _): PlaylistDetailView(playlistID: s.id)
                }
            } label: {
                CoverCardBody(
                    coverURL: item.coverURL,
                    title: item.name,
                    subtitle: item.platform.shortBadge,
                    playCount: item.playCount
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func artistCards(_ items: ArraySlice<ArtistSummary>) -> some View {
        ForEach(items) { artist in
            NavigationLink {
                ArtistDetailView(artistID: artist.id)
            } label: {
                VStack(spacing: 10) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func albumCards(_ items: ArraySlice<AlbumSummary>) -> some View {
        ForEach(items) { album in
            NavigationLink {
                AlbumDetailView(albumID: album.id)
            } label: {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func playlistCards(_ items: ArraySlice<PlaylistSummary>) -> some View {
        ForEach(items) { playlist in
            NavigationLink {
                PlaylistDetailView(playlistID: playlist.id)
            } label: {
                CoverCardBody(
                    coverURL: playlist.coverURL?.resizedImageURL(384),
                    title: playlist.name,
                    playCount: playlist.playCount
                )
            }
            .buttonStyle(.plain)
        }
    }
}
