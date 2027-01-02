import SwiftUI

@MainActor
final class ExploreViewModel: ObservableObject {
    /// Shared so category selection and loaded pages survive sidebar switches.
    static let shared = ExploreViewModel()

    static let categories: [String] = [
        "全部", "推荐歌单", "精品歌单", "排行榜", "官方",
        "华语", "流行", "摇滚", "民谣", "电子", "轻音乐", "说唱", "爵士", "古典",
        "影视原声", "ACG", "古风", "怀旧", "治愈", "放松", "伤感", "快乐",
        "学习", "工作", "运动", "驾车", "夜晚",
    ]

    @Published var selectedCategory = "全部"
    @Published var playlists: [PlaylistSummary] = []
    @Published var toplists: [ToplistItem] = []
    @Published var isLoading = false
    @Published var hasMore = true
    private(set) var loadedScope: String?
    private var offset = 0
    private var highQualityBefore = 0
    private var loadTask: Task<Void, Never>?
    private var loadVersion = 0

    func syncScope(_ scope: String?) async {
        if loadedScope == scope && (!playlists.isEmpty || !toplists.isEmpty) { return }
        await reload(scope: scope, clearBeforeLoad: true)
    }

    func refresh(scope: String?) async {
        await reload(scope: scope, clearBeforeLoad: false)
    }

    private func reload(scope: String?, clearBeforeLoad: Bool) async {
        loadedScope = scope
        offset = 0
        highQualityBefore = 0
        hasMore = true
        loadTask?.cancel()
        loadVersion += 1
        isLoading = false
        if clearBeforeLoad {
            playlists = []
            toplists = []
            await loadMore()
            return
        }
        let version = loadVersion
        let category = selectedCategory
        isLoading = true
        defer { if version == loadVersion { isLoading = false } }
        switch category {
        case "排行榜":
            let lists = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.toplists(provider: .netease)
            }
            guard version == loadVersion, !Task.isCancelled else { return }
            if let lists, !lists.isEmpty {
                withAnimation(.easeInOut(duration: 0.22)) { toplists = lists }
            }
            hasMore = false
        case "推荐歌单":
            let result = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.personalizedPlaylists(limit: 40, provider: .netease)
            }
            guard version == loadVersion, !Task.isCancelled else { return }
            if let result, !result.isEmpty {
                withAnimation(.easeInOut(duration: 0.22)) { playlists = result }
            }
            hasMore = false
        case "精品歌单":
            let page = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.highQualityPlaylists(limit: 30, before: 0, provider: .netease)
            }
            guard version == loadVersion, !Task.isCancelled else { return }
            if let page, !page.playlists.isEmpty {
                withAnimation(.easeInOut(duration: 0.22)) { playlists = page.playlists }
                highQualityBefore = page.lasttime ?? 0
                hasMore = page.more ?? false
            }
        default:
            let page = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.topPlaylists(category: category, limit: 30, offset: 0, provider: .netease)
            }
            guard version == loadVersion, !Task.isCancelled else { return }
            if let page, !page.playlists.isEmpty {
                withAnimation(.easeInOut(duration: 0.22)) { playlists = page.playlists }
                offset = page.playlists.count
                hasMore = page.more ?? false
            }
        }
    }

    func select(_ category: String) {
        guard category != selectedCategory || playlists.isEmpty else { return }
        selectedCategory = category
        playlists = []
        offset = 0
        highQualityBefore = 0
        hasMore = true
        loadTask?.cancel()
        loadVersion += 1
        isLoading = false
        loadTask = Task { await loadMore() }
    }

    func loadMore() async {
        guard !isLoading, hasMore else { return }
        let version = loadVersion
        let category = selectedCategory
        func isCurrent() -> Bool { version == loadVersion && !Task.isCancelled }
        isLoading = true
        defer { if version == loadVersion { isLoading = false } }

        switch category {
        case "排行榜":
            let lists = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.toplists(provider: .netease)
            }
            guard isCurrent() else { return }
            if let lists { toplists = lists }
            hasMore = false
        case "推荐歌单":
            let result = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.personalizedPlaylists(limit: 100, provider: .netease)
            }
            guard isCurrent() else { return }
            if let result { playlists = result }
            hasMore = false
        case "精品歌单":
            let result = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.highQualityPlaylists(before: highQualityBefore, provider: .netease)
            }
            guard isCurrent() else { return }
            if let result {
                let existing = Set(playlists.map(\.id))
                playlists += result.playlists.filter { !existing.contains($0.id) }
                highQualityBefore = result.lasttime ?? 0
                hasMore = result.more ?? false
            } else {
                hasMore = false
            }
        default:
            let result = try? await MusicAPI.withNeteaseRecommendationSession {
                try await MusicAPI.topPlaylists(category: category, offset: offset, provider: .netease)
            }
            guard isCurrent() else { return }
            if let result {
                let existing = Set(playlists.map(\.id))
                playlists += result.playlists.filter { !existing.contains($0.id) }
                offset += 50
                hasMore = (result.more ?? false) && offset < 500
            } else {
                hasMore = false
            }
        }
    }
}

struct ExploreView: View {
    @EnvironmentObject private var account: AccountStore
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""
    @AppStorage(HomeFeedBlock.orderKey) private var homeFeedOrder = HomeFeedBlock.defaultOrder
    @State private var selectedPlatform: MusicPlatform?

    private var enabledPlatforms: [MusicPlatform] {
        HomeFeedBlock.enabledPlatforms(
            blocks: homeFeedBlocks,
            order: homeFeedOrder,
            active: account.activePlatform
        )
    }

    var body: some View {
        let platforms = enabledPlatforms
        let platform: MusicPlatform = {
            if let selectedPlatform, platforms.contains(selectedPlatform) {
                return selectedPlatform
            }
            if platforms.contains(account.activePlatform) {
                return account.activePlatform
            }
            return platforms.first ?? account.activePlatform
        }()
        let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
        let content = Group {
            switch platform {
            case .netease: NeteaseExploreView()
            case .qq: QQExploreView()
            case .qishui: QishuiExploreView()
            case .kugou: KugouExploreView()
            case .bodian: BodianExploreView()
            case .spotify: SpotifyExploreView()
            case .appleMusic: AppleMusicExploreView()
            }
        }
        .id(platform)
        let tabs = DiscoveryPlatformTabs(platforms: platforms, selected: platform, label: "精选与探索平台") {
            selectedPlatform = $0
        }
        Group {
            if isIOS26 {
                // 仅限 iOS 26.x：用 safeAreaInset 让内部 ScrollView 直接贴合导航栏底部，
                // 下滑时大标题才会丝滑收缩为居中显示的小标题；iOS 27+ 保持原样不动。
                content
                    .safeAreaInset(edge: .top, spacing: 0) { tabs }
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.large)
                    #endif
            } else {
                VStack(spacing: 0) {
                    tabs
                    content
                }
            }
        }
        .navigationTitle(platform.isExtraPlatform ? "探索" : "精选")
    }
}

private struct NeteaseExploreView: View {
    @ObservedObject private var model = ExploreViewModel.shared
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination

    private var scope: String {
        if account.hasAuthCookie { return account.offlineScope ?? "netease:active" }
        return "netease:\(SavedNeteaseSession.shared.homeAccountID.map(String.init) ?? "guest")"
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                categoryChips
                    .padding(.top, 8)

                if model.selectedCategory == "排行榜" {
                    ToplistGrid(toplists: model.toplists, sourcePlatform: .netease)
                        .padding(.horizontal, Theme.Layout.contentInset)
                } else {
                    CardGrid {
                        ForEach(Array(model.playlists.enumerated()), id: \.element.id) { index, playlist in
                            let destination = Destination.recommendedPlaylist(playlist.id, .netease)
                            Button {
                                openDestination(destination)
                            } label: {
                                CoverCardBody(
                                    coverURL: playlist.coverURL?.resizedImageURL(576),
                                    title: playlist.name,
                                    playCount: playlist.playCount
                                ) {
                                    playPlaylist(playlist.id)
                                }
                            }
                            .buttonStyle(.plain)
                            .playlistPreloadBreathing(for: destination)
                            .staggeredAppearance(index: index % 10, id: "explore-\(playlist.id)")
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)

                    if model.isLoading {
                        HStack {
                            Spacer()
                            ProgressView().controlSize(.small)
                            Spacer()
                        }
                        .padding(.vertical, 20)
                    } else if model.hasMore {
                        Color.clear
                            .frame(height: 1)
                            .onAppear {
                                Task { await model.loadMore() }
                            }
                    }
                }

                PlayerClearanceSpacer()
            }
        }
        .task(id: scope) {
            await model.syncScope(scope)
        }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await model.refresh(scope: scope) }
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Spacer().frame(width: Theme.Layout.contentInset - 8)
                ForEach(ExploreViewModel.categories, id: \.self) { category in
                    Button {
                        model.select(category)
                    } label: {
                        Text(LocalizedStringKey(category))
                    }
                    .buttonStyle(.chip(isSelected: model.selectedCategory == category))
                }
                Spacer().frame(width: Theme.Layout.contentInset - 8)
            }
            .padding(.vertical, 2)
        }
        .shelfEdgeClip()
    }

    private func playPlaylist(_ id: Int) {
        Task {
            guard let detail = try? await MusicAPI.playlistDetail(id: id, sourcePlatform: .netease) else { return }
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                let ids = detail.playlist.trackIds.map(\.id)
                tracks = (try? await MusicAPI.songDetails(ids: Array(ids.prefix(500)), sourcePlatform: .netease))?.songs ?? []
            }
            player.play(tracks: tracks, source: .playlist(id),
                        origin: .playlist(detail.playlist, platform: .netease),
                        context: .playlist(id: id, name: detail.playlist.name))
        }
    }
}

// MARK: - Toplist grid

struct ToplistGrid: View {
    let toplists: [ToplistItem]
    var sourcePlatform: MusicPlatform? = nil
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 20)],
            alignment: .leading, spacing: 20
        ) {
            ForEach(toplists) { toplist in
                let destination = sourcePlatform.map { Destination.recommendedPlaylist(toplist.id, $0, chart: true) } ?? .chartPlaylist(toplist.id)
                Button {
                    openDestination(destination)
                } label: {
                    HStack(spacing: 14) {
                        CachedAsyncImage(url: toplist.coverImgUrl?.resizedImageURL(256))
                            .frame(width: 110, height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        VStack(alignment: .leading, spacing: 5) {
                            Text(toplist.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(toplist.updateFrequency ?? "")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(toplist.tracks.prefix(3).enumerated()), id: \.offset) { i, preview in
                                    Text("\(i + 1). \(preview.first) - \(preview.second)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .playlistPreloadBreathing(for: destination)
            }
        }
    }
}

struct ToplistsView: View {
    @State private var toplists: [ToplistItem] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ToplistGrid(toplists: toplists)
                    .padding(Theme.Layout.contentInset)
                PlayerClearanceSpacer()
            }
        }
        .navigationTitle("排行榜")
        .task {
            if toplists.isEmpty {
                toplists = (try? await MusicAPI.toplists()) ?? []
            }
        }
    }
}
