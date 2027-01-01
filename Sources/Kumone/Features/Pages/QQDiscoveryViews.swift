import SwiftUI

struct QQHomeView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    private var player: PlayerService { PlayerService.shared }

    @State private var playlists: [QQMusicAuth.PlaylistSummary]
    @State private var charts: [QQMusicAuth.PlaylistSummary]
    @State private var newSongs: [Track]
    @State private var newAlbums: [QQMusicAuth.AlbumSummary]
    @State private var topArtists: [QQMusicAuth.ArtistSummary]
    @State private var isLoading: Bool
    @State private var loadedHomeUin: String
    /// 当前平台自己的推荐页也用同一个可折叠标题。
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""

    /// 内嵌模式：作为「多平台推荐」板块显示时，不自己套 ScrollView 与导航标题。
    private let embedded: Bool

    @MainActor
    init(embedded: Bool = false) {
        self.embedded = embedded
        let cached = QQMusicAuth.shared.cachedHomeData()
        _playlists = State(initialValue: cached?.playlists ?? [])
        _charts = State(initialValue: cached?.charts ?? [])
        _newSongs = State(initialValue: cached?.newSongs ?? [])
        _newAlbums = State(initialValue: cached?.newAlbums ?? [])
        _topArtists = State(initialValue: cached?.topArtists ?? [])
        _isLoading = State(initialValue: cached == nil)
        _loadedHomeUin = State(initialValue: QQMusicAuth.shared.homeAccountUin)
    }

    // 推荐页板块不再提供管理开关，固定全部展示。
    private func showsHomeSection(_ key: String) -> Bool { true }

    private enum QQHomeColumn { case all, left, right }

    var body: some View {
        if embedded {
            embeddedBody
        } else if showsMultiPlatformFeed {
            // 多平台形态：推荐页就是按设置顺序排的块列表，当前平台也是其中一块。
            HomeFeedBlocksShelf()
        } else {
            scrollingBody
        }
    }

    private var showsMultiPlatformFeed: Bool { HomeFeedBlock.sanitized(homeFeedBlocks, active: account.activePlatform).count > 1 }

    private var embeddedBody: some View {
        homeBody(featureCardWidth: FeatureCard.designWidth, featureGap: 16, columns: .all)
            .task(id: qqAuth.homeAccountUin) { await loadHomeIfNeeded() }
            .onChange(of: dailyRefresh.refreshToken) { _ in
                Task { await loadHomeIfNeeded(silentForce: true) }
            }
            .onChange(of: dailyRefresh.homeRefreshToken) { _ in
                Task { await loadHomeIfNeeded(silentForce: true) }
            }
    }

    private var scrollingBody: some View {
        GeometryReader { geometry in
            #if os(iOS)
            if HomeView.splitsLandscape(geometry.size) {
                let half = geometry.size.width / 2
                let inset = max(8, Theme.Layout.contentInset * 0.5)
                let gap: CGFloat = 10
                let featureWidth = max(96, (half - 2 * inset - 2 * gap) / 3)
                HStack(alignment: .top, spacing: 0) {
                    ScrollView {
                        homeBody(featureCardWidth: featureWidth, featureGap: gap, columns: .left)
                    }
                    .frame(width: half)
                    .compatSymmetricTopEdgeEffect()

                    ScrollView {
                        homeBody(featureCardWidth: featureWidth, featureGap: gap, columns: .right)
                    }
                    .frame(width: half)
                    .compatSymmetricTopEdgeEffect()
                }
            } else {
                ScrollView {
                    homeBody(featureCardWidth: FeatureCard.designWidth, featureGap: 16, columns: .all)
                }
            }
            #else
            ScrollView {
                homeBody(featureCardWidth: FeatureCard.designWidth, featureGap: 16, columns: .all)
            }
            #endif
        }
        .navigationTitle(embedded ? "" : "推荐")
        .task(id: qqAuth.homeAccountUin) { await loadHomeIfNeeded() }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await loadHomeIfNeeded(silentForce: true) }
        }
    }

    private func loadHomeIfNeeded(silentForce: Bool = false) async {
        let uin = qqAuth.homeAccountUin
        if loadedHomeUin != uin {
            loadedHomeUin = uin
            playlists = []
            charts = []
            newSongs = []
            newAlbums = []
            topArtists = []
        }
        if !silentForce, let cached = qqAuth.cachedHomeData(), playlists.isEmpty && charts.isEmpty {
            playlists = cached.playlists
            charts = cached.charts
            newSongs = cached.newSongs
            newAlbums = cached.newAlbums
            topArtists = cached.topArtists
            isLoading = false
        } else if !silentForce, playlists.isEmpty && charts.isEmpty {
            isLoading = true
        }
        let data = await qqAuth.fetchHomeData()
        guard !Task.isCancelled, uin == qqAuth.homeAccountUin else { return }
        if !data.playlists.isEmpty || !data.charts.isEmpty || !data.newSongs.isEmpty ||
            !data.newAlbums.isEmpty || !data.topArtists.isEmpty {
            playlists = data.playlists
            charts = data.charts
            newSongs = data.newSongs
            newAlbums = data.newAlbums
            topArtists = data.topArtists
        }
        isLoading = false
    }

    private func homeBody(featureCardWidth: CGFloat, featureGap: CGFloat, columns: QQHomeColumn) -> some View {
        let shortcuts = HomeSupplement.shortcuts.filter { slot in
            showsHomeSection(slot.rawValue) && (slot != .heartbeat || account.activePlatform == .qq)
        }
        return LazyVStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
            if columns != .right, !shortcuts.isEmpty {
                featureCards(width: featureCardWidth, gap: featureGap, shortcuts: shortcuts)
                    .padding(.top, 8)
            }

            if isLoading && playlists.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Layout.sectionSpacing) {
                    SkeletonShelf()
                    SkeletonShelf()
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                if columns != .right, showsHomeSection(HomeFeedSlot.recommendedPlaylists.rawValue), !playlists.isEmpty {
                    Shelf(title: "推荐歌单", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(playlists) { item in
                            NavigationLink {
                                QQPlaylistDetailView(playlist: item, publicRead: true)
                            } label: {
                                CoverCardBody(
                                    coverURL: URL(string: item.coverURL),
                                    title: item.name,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if columns != .right, showsHomeSection(HomeFeedSlot.regionalHits.rawValue), !newSongs.isEmpty {
                    Shelf(title: "新歌首发", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(newSongs.prefix(16)) { track in
                            let play = { player.play(tracks: newSongs, source: .none, startAt: track) }
                            RecommendationTrackCard(track: track, play: play) {
                                VStack(alignment: .leading, spacing: 6) {
                                    CachedAsyncImage(url: URL(string: track.album.picUrl ?? ""), animated: false)
                                        .frame(width: Theme.Layout.cardSize, height: Theme.Layout.cardSize)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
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
                        }
                    }
                }

                if columns != .left, showsHomeSection(HomeFeedSlot.charts.rawValue), !charts.isEmpty {
                    Shelf(title: "排行榜", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(charts) { item in
                            NavigationLink {
                                QQPlaylistDetailView(playlist: item, publicRead: true)
                            } label: {
                                CoverCardBody(
                                    coverURL: URL(string: item.coverURL),
                                    title: item.name,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if columns != .left, showsHomeSection(HomeSupplement.newAlbums.rawValue), !newAlbums.isEmpty {
                    Shelf(title: "新碟上架", rowHeight: Theme.Layout.coverShelfHeight) {
                        ForEach(newAlbums) { album in
                            NavigationLink {
                                QQAlbumDetailView(album: album)
                            } label: {
                                CoverCardBody(
                                    coverURL: URL(string: album.coverURL),
                                    title: album.name,
                                    subtitle: album.artistName,
                                    titleLineLimit: Theme.Layout.shelfTitleLineLimit
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if columns != .left, showsHomeSection(HomeSupplement.topArtists.rawValue), !topArtists.isEmpty {
                    Shelf(title: "推荐歌手", rowHeight: Theme.Layout.artistShelfHeight) {
                        ForEach(topArtists) { artist in
                            NavigationLink(value: Destination.qqTrackArtist(ArtistRef(id: Int(artist.id) ?? 0, name: artist.name, qqMid: artist.mid))) {
                                VStack(spacing: 8) {
                                    CachedAsyncImage(url: URL(string: artist.coverURL), animated: false)
                                        .frame(width: 112, height: 112)
                                        .clipShape(Circle())
                                    Text(artist.name)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }
                                .frame(width: 116)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if !embedded { PlayerClearanceSpacer() }
        }
        .padding(.bottom, embedded ? 0 : 12)
    }

    private func featureCards(width: CGFloat, gap: CGFloat, shortcuts: [HomeSupplement]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: gap) {
                Color.clear.frame(width: max(0, Theme.Layout.contentInset - 16), height: 1)
                if shortcuts.contains(.daily) {
                    NavigationLink(value: Destination.recommendationSongs(.qq, roaming: false)) {
                        FeatureCard(
                            title: "每日推荐",
                            subtitle: "每天 30 首，发现好音乐",
                            icon: "calendar",
                            gradient: Theme.brandCardColors(.qq),
                            dailyPlatform: .qq,
                            showsDate: true,
                            width: width
                        )
                    }
                    .buttonStyle(.plain)
                }

                if shortcuts.contains(.privateFM) {
                    Button {
                        player.startFM(platform: .qq)
                    } label: {
                        FeatureCard(
                            title: "私人漫游",
                            subtitle: "根据你的口味漫游好音乐",
                            icon: "wave.3.right.circle.fill",
                            gradient: Theme.brandCardColors(.qq),
                            width: width
                        )
                    }
                    .buttonStyle(.interactiveCard)
                }

                if shortcuts.contains(.heartbeat) {
                    Button {
                        Task {
                            let tracks = await qqAuth.fetchFMTracks()
                            if !tracks.isEmpty {
                                player.play(tracks: tracks, source: .none)
                            } else {
                                ToastCenter.shared.show("暂无心动推荐歌曲")
                            }
                        }
                    } label: {
                        FeatureCard(
                            title: "心动模式",
                            subtitle: "从喜欢的歌开始",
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
}

struct QQExploreView: View {
    private static let categories = ["推荐歌单", "精品歌单", "排行榜", "华语", "流行", "摇滚", "民谣", "电子", "轻音乐", "影视原声", "ACG", "欧美", "日语", "韩语", "说唱", "古风", "爵士", "古典"]

    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    @State private var selected = "推荐歌单"
    @State private var playlists: [QQMusicAuth.PlaylistSummary]
    @State private var hasMore: Bool
    @State private var pending: UUID?
    private var isLoading: Bool { pending != nil }

    @MainActor
    init() {
        let cached = QQMusicAuth.shared.cachedExplore(category: "推荐歌单") ?? []
        _playlists = State(initialValue: cached)
        _hasMore = State(initialValue: cached.count >= 30)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Spacer().frame(width: Theme.Layout.contentInset - 8)
                        ForEach(Self.categories, id: \.self) { cat in
                            Button {
                                selected = cat
                            } label: {
                                Text(cat)
                            }
                            .buttonStyle(.chip(isSelected: selected == cat))
                        }
                        Spacer().frame(width: Theme.Layout.contentInset - 8)
                    }
                    .padding(.vertical, 2)
                }
                .shelfEdgeClip()
                .padding(.top, 8)

                if isLoading && playlists.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    CardGrid {
                        ForEach(playlists) { item in
                            NavigationLink {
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
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if hasMore {
                        HStack {
                            Spacer()
                            Button(isLoading ? "加载中…" : "加载更多") {
                                Task { await load(append: true) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isLoading)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                }
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("精选")
        .task(id: qqAuth.homeAccountUin + ":" + selected) {
            playlists = qqAuth.cachedExplore(category: selected) ?? []
            hasMore = selected != "排行榜" && playlists.count >= 30
            await load(append: false)
        }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await load(append: false) }
        }
    }

    private func load(append: Bool) async {
        guard !append || !isLoading else { return }
        let request = UUID(), category = selected, account = qqAuth.homeAccountUin
        pending = request
        defer { if pending == request { pending = nil } }
        let offset = append ? playlists.count : 0
        let res = await qqAuth.fetchExplore(category: category, offset: offset)
        guard !Task.isCancelled, pending == request, selected == category, qqAuth.homeAccountUin == account else { return }
        if append {
            let existing = Set(playlists.map(\.id))
            playlists += res.playlists.filter { !existing.contains($0.id) }
        } else {
            playlists = res.playlists
        }
        hasMore = res.more
    }
}

struct QQAlbumDetailView: View {
    let album: QQMusicAuth.AlbumSummary
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    private var player: PlayerService { PlayerService.shared }
    @State private var detail: QQMusicAuth.AlbumDetail?
    @State private var isLoading = true
    @State private var containerSize: CGSize = .zero
    #if os(iOS)
    var coverPreference = CollectionCoverPreference()
    #endif

    private var isLandscape: Bool {
        containerSize.width > containerSize.height && containerSize.width >= 540
    }

    private var heroWidth: CGFloat {
        guard isLandscape else { return 0 }
        return 12 + min(336, max(218, (containerSize.width - 24) * 0.38))
    }

    var body: some View {
        GeometryReader { geo in
            albumContent(size: geo.size)
                .onAppear { containerSize = geo.size }
                .onChange(of: geo.size) { containerSize = $0 }
        }
        .navigationTitle("专辑")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: album.mid) {
            isLoading = true
            detail = await qqAuth.fetchAlbumDetail(albumMid: album.mid)
            isLoading = false
        }
    }

    @ViewBuilder
    private func albumContent(size: CGSize) -> some View {
        let songs = isLoading ? [] : (detail?.songs ?? [])
        #if os(iOS)
        let styleKey = coverPreference.style(landscape: isLandscape)
        if let gradientStyle = CollectionGradientStyle(rawValue: styleKey) {
            GradientCollectionPage(
                width: size.width,
                rowsProvideClearance: false,
                landscapeLeftWidth: isLandscape ? heroWidth : nil,
                coverURL: URL(string: album.coverURL),
                style: gradientStyle,
                portraitSquareCover: false,
                title: detail?.album.name ?? album.name,
                author: detail?.album.artistName ?? album.artistName,
                description: detail?.description.isEmpty == false ? detail?.description : nil,
                canPlay: !songs.isEmpty,
                play: { player.play(tracks: songs, source: .none) },
                shuffle: { player.playShuffled(tracks: songs, source: .none) }
            ) {
                EmptyView()
            } rows: {
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else {
                    TrackListView(tracks: songs, source: .none, layout: .stack)
                        .padding(.horizontal, Theme.Layout.contentInset - 10)
                }
            }
        } else if isLandscape {
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    albumClassicHero(songs: songs)
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                    PlayerClearanceSpacer()
                }
                .frame(width: heroWidth)
                .compatSymmetricTopEdgeEffect()

                ScrollView {
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                    } else {
                        TrackListView(tracks: songs, source: .none, layout: .stack)
                            .padding(.horizontal, Theme.Layout.contentInset - 10)
                    }
                    PlayerClearanceSpacer()
                }
                .compatSymmetricTopEdgeEffect()
            }
        } else {
            albumClassicPortrait(songs: songs)
        }
        #else
        albumClassicPortrait(songs: songs)
        #endif
    }

    private func albumClassicPortrait(songs: [Track]) -> some View {
        TrackListScrollView(trackIDs: songs.map(\.id)) {
            VStack(alignment: .leading, spacing: 16) {
                albumClassicHero(songs: songs)
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 14)
        } rows: { layout in
            TrackListView(tracks: songs, source: .none, layout: layout)
                .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
        }
    }

    private func albumClassicHero(songs: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                CachedAsyncImage(url: URL(string: album.coverURL), animated: false)
                    .frame(width: 112, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text(detail?.album.name ?? album.name)
                        .font(.system(size: 20, weight: .bold))
                        .lineLimit(2)
                    let artist = detail?.album.artistName ?? album.artistName
                    if !artist.isEmpty {
                        Text(artist)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    if let desc = detail?.description, !desc.isEmpty {
                        Text(desc)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            if !songs.isEmpty {
                HStack(spacing: 10) {
                    Button {
                        player.play(tracks: songs, source: .none)
                    } label: {
                        Label("播放全部 (\(songs.count))", systemImage: "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Theme.accentGradient, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                    #if os(iOS)
                    CollectionShuffleButton(enabled: true) {
                        player.playShuffled(tracks: songs, source: .none)
                    }
                    #endif
                }
            }
        }
    }
}

struct QQArtistDetailView: View {
    let artist: QQMusicAuth.ArtistSummary
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    private var player: PlayerService { PlayerService.shared }
    @State private var tab = 0
    @State private var detail: QQMusicAuth.ArtistDetail?
    @State private var songs: [Track] = []
    @State private var showAllSongs = false
    @State private var hasMoreSongs = true
    @State private var isLoadingAllSongs = false
    @State private var isLoading = true
    @State private var query = ""
    @State private var showSearch = false

    var body: some View {
        GeometryReader { geo in
            let allSongs = songs.isEmpty ? (detail?.hotSongs ?? []) : songs
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let visibleSongs = trimmed.isEmpty ? allSongs : allSongs.filter {
                "\($0.name) \($0.artistNames)".localizedCaseInsensitiveContains(trimmed)
            }
            let coverURL = URL(string: detail?.artist.coverURL ?? artist.coverURL)
            #if os(iOS)
            let isLandscape = HomeView.splitsLandscape(geo.size)
            let leftW: CGFloat? = isLandscape ? max(240, min(420, geo.size.width * 0.42)) : nil
            GradientCollectionPage(
                width: geo.size.width,
                landscapeLeftWidth: leftW,
                coverURL: coverURL,
                style: .soft,
                portraitSquareCover: true,
                title: detail?.artist.name ?? artist.name,
                artistLogoAliases: [],
                author: "QQ 音乐歌手",
                description: nil,
                canPlay: !allSongs.isEmpty,
                play: { player.play(tracks: allSongs, source: .none) },
                shuffle: { player.playShuffled(tracks: allSongs, source: .none) },
                searchLabel: "在热门歌曲内查找",
                search: {
                    if tab != 0 { tab = 0 }
                    showSearch.toggle()
                    if !showSearch { query = "" }
                },
                floatingSearchText: $query,
                floatingSearchActive: $showSearch,
                floatingSearchPlaceholder: "搜索歌手热门歌曲"
            ) {
                HStack(spacing: 12) {
                    Picker("", selection: $tab) {
                        Text("热门歌曲").tag(0)
                        Text("专辑").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 200)
                    Spacer()
                    Text(tab == 0 ? "\(!trimmed.isEmpty ? visibleSongs.count : max(detail?.totalSongCount ?? 0, visibleSongs.count)) 首" : "\(detail?.albums.count ?? 0) 张专辑")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            } rows: {
                VStack(spacing: 14) {
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                    } else if tab == 0 {
                        if visibleSongs.isEmpty {
                            EmptyStateView(icon: "music.note", title: "暂无热门歌曲").frame(minHeight: 200)
                        } else {
                            let displayedSongs = (showAllSongs || !trimmed.isEmpty) ? visibleSongs : Array(visibleSongs.prefix(50))
                            TrackListView(tracks: displayedSongs, source: .none, layout: .stack)
                                .padding(.horizontal, Theme.Layout.contentInset - 10)
                            if trimmed.isEmpty && ((!showAllSongs && (visibleSongs.count > 50 || hasMoreSongs)) || (showAllSongs && hasMoreSongs)) {
                                HStack {
                                    Spacer()
                                    Button {
                                        Task { await loadMoreQQSongs() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if isLoadingAllSongs {
                                                ProgressView().controlSize(.small)
                                            }
                                            Text(isLoadingAllSongs ? "加载中…" : (showAllSongs ? "加载更多" : "查看全部"))
                                                .font(.subheadline.weight(.medium))
                                        }
                                        .padding(.horizontal, 20)
                                        .padding(.vertical, 9)
                                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isLoadingAllSongs)
                                    Spacer()
                                }
                                .padding(.top, 4)
                            }
                        }
                    } else {
                        let albums = detail?.albums ?? []
                        if albums.isEmpty {
                            EmptyStateView(icon: "square.stack", title: "暂无专辑")
                                .frame(minHeight: 200)
                        } else {
                            CardGrid {
                                ForEach(albums) { alb in
                                    NavigationLink {
                                        QQAlbumDetailView(album: alb)
                                    } label: {
                                        CoverCardBody(
                                            coverURL: URL(string: alb.coverURL),
                                            title: alb.name,
                                            subtitle: alb.publishYear.isEmpty ? nil : alb.publishYear
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, Theme.Layout.contentInset)
                        }
                    }
                }
            }
            .toolbar {
                if leftW == nil {
                    GlassToolbarItem {
                        Button {
                            if tab != 0 { tab = 0 }
                            showSearch.toggle()
                            if !showSearch { query = "" }
                        } label: {
                            Label("在热门歌曲内查找", systemImage: "magnifyingglass")
                        }
                    }
                    GlassToolbarItem {
                        ArtistPlatformSwitchMenu(
                            artistName: detail?.artist.name ?? artist.name,
                            currentPlatform: .qq
                        )
                    }
                }
            }
            #else
            artistPortrait(songs: visibleSongs)
            #endif
        }
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #else
        .navigationTitle("歌手")
        #endif
        .task(id: artist.mid) {
            isLoading = true
            showAllSongs = false
            isLoadingAllSongs = false
            let loaded = await qqAuth.fetchArtistDetail(singerMid: artist.mid)
            detail = loaded
            songs = loaded?.hotSongs ?? []
            hasMoreSongs = songs.count >= 30
            isLoading = false
        }
    }

    private func loadMoreQQSongs() async {
        guard !isLoadingAllSongs else { return }
        showAllSongs = true
        guard hasMoreSongs else { return }
        isLoadingAllSongs = true
        defer { isLoadingAllSongs = false }
        var seen = Set(songs.map(\.id))
        var begin = songs.count
        var more = false
        for _ in 0..<3 {
            let page = await qqAuth.fetchArtistSongs(singerMid: artist.mid, begin: begin, number: 100)
            guard !page.songs.isEmpty else {
                more = false
                break
            }
            var added = 0
            for song in page.songs where seen.insert(song.id).inserted {
                songs.append(song)
                added += 1
            }
            more = page.hasMore && added > 0
            begin += page.songs.count
            if !more { break }
        }
        hasMoreSongs = more
    }

    #if os(macOS)
    private var artistHero: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                CachedAsyncImage(url: URL(string: artist.coverURL), animated: false)
                    .frame(width: 84, height: 84)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 8) {
                    Text(detail?.artist.name ?? artist.name)
                        .font(.system(size: 22, weight: .bold))
                    if let hot = detail?.hotSongs, !hot.isEmpty {
                        Button {
                            player.play(tracks: hot, source: .none)
                        } label: {
                            Label("播放热门", systemImage: "play.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Theme.accentGradient, in: Capsule())
                        }
                        .buttonStyle(.pressable)
                    }
                }
                Spacer()
            }
            Picker("", selection: $tab) {
                Text("热门歌曲").tag(0)
                Text("专辑").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220)
        }
    }

    private func artistPortrait(songs: [Track]) -> some View {
        TrackListScrollView(trackIDs: songs.map(\.id)) {
            VStack(alignment: .leading, spacing: 16) {
                artistHero
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 200)
                } else if tab == 1 {
                    let albums = detail?.albums ?? []
                    if albums.isEmpty {
                        EmptyStateView(icon: "square.stack", title: "暂无专辑")
                            .frame(minHeight: 200)
                    } else {
                        CardGrid {
                            ForEach(albums) { alb in
                                NavigationLink {
                                    QQAlbumDetailView(album: alb)
                                } label: {
                                    CoverCardBody(coverURL: URL(string: alb.coverURL), title: alb.name)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, 14)
        } rows: { layout in
            if tab == 0 {
                TrackListView(tracks: songs, source: .none, layout: layout)
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            }
        } footer: {
            PlayerClearanceSpacer()
        }
    }
    #endif
}
