import SwiftUI

struct DailySongsView: View {
    @State private var tracks: [Track]
    @State private var isLoading: Bool
    @State private var errorMessage: String?

    private var player: PlayerService { PlayerService.shared }
    private let requestedPlatform: MusicPlatform?
    private let roaming: Bool
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var dailyRefresh = DailyRefreshCoordinator.shared
    @State private var publicList = false

    private var platform: MusicPlatform { requestedPlatform ?? account.activePlatform }
    private var title: LocalizedStringKey { roaming ? "私人漫游" : "每日推荐" }
    private var receipt: PlayContext? { !roaming && platform == account.activePlatform ? .daily : nil }

    @MainActor
    init(platform: MusicPlatform? = nil, roaming: Bool = false) {
        requestedPlatform = platform
        self.roaming = roaming
        if !roaming, (platform ?? AccountStore.shared.activePlatform) == .qq,
           let cached = QQMusicAuth.shared.cachedDailyTracks(), !cached.isEmpty {
            _tracks = State(initialValue: cached)
            _isLoading = State(initialValue: false)
        } else {
            _tracks = State(initialValue: [])
            _isLoading = State(initialValue: true)
        }
    }

    #if os(iOS)
    private var coverPreference = CollectionCoverPreference()
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geo in
                if !roaming, HomeView.splitsLandscape(geo.size),
                   coverPreference.style(landscape: true) == "coverFlow",
                   !tracks.isEmpty, !isLoading, errorMessage == nil {
                    dailyCovers(width: geo.size.width)
                } else {
                    listContent
                }
            }
            #else
            listContent
            #endif
        }
        .task { await load() }
        .refreshable { await load(force: true) }
        .onChange(of: dailyRefresh.refreshToken) { _ in
            Task { await load(force: true) }
        }
    }

    #if os(iOS)
    private func dailyCovers(width: CGFloat) -> some View {
        GradientCollectionPage(
            width: width, landscapeLeftWidth: max(240, min(420, width * 0.42)),
            coverURL: nil, style: .coverFlow, portraitSquareCover: true,
            coverFlowItems: tracks.map {
                CoverFlowStripItem(id: String($0.id), coverURL: $0.album.picUrl?.resizedImageURL(768),
                                   title: $0.name, subtitle: $0.artistNames)
            },
            coverFlowOpen: { index in
                guard tracks.indices.contains(index) else { return }
                player.play(tracks: tracks, source: receipt == nil ? .none : .daily,
                            startAt: tracks[index], context: receipt)
            },
            title: String(localized: "每日推荐", bundle: AppLanguage.bundle), author: platform.displayName, description: nil,
            play: { player.play(tracks: tracks, source: receipt == nil ? .none : .daily, context: receipt) },
            shuffle: { player.playShuffled(tracks: tracks, source: receipt == nil ? .none : .daily, context: receipt) }
        ) { EmptyView() } rows: { EmptyView() }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { Task { await load(force: true) } } label: {
                    Label("刷新每日推荐", systemImage: "arrow.clockwise")
                }
            }
        }
    }
    #endif

    private var listContent: some View {
        let displayed = isLoading || errorMessage != nil ? [] : tracks
        return TrackListScrollView(trackIDs: displayed.map(\.id)) {
            VStack(alignment: .leading, spacing: 20) {
                header
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                if isLoading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(minHeight: 300)
                } else if tracks.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌曲")
                        .frame(minHeight: 300)
                }
            }
        } rows: { layout in
            TrackListView(
                tracks: displayed,
                source: receipt == nil ? .none : .daily,
                context: receipt,
                recommendationContext: !roaming && !publicList && platform == .netease && account.hasAuthCookie ? .daily : nil,
                onRecommendationReplaced: { rejected, replacement in
                    tracks.replaceRecommendation(rejected, with: replacement)
                },
                layout: layout
            )
            .padding(.horizontal, Theme.Layout.contentInset - 10)
        } footer: {
            PlayerClearanceSpacer()
        }
        .navigationTitle(title)
    }

    @ViewBuilder
    private var header: some View {
        #if os(iOS)
        plainHeader
        #else
        bannerHeader
        #endif
    }

    /// On a phone the banner art took a third of the screen before the first
    /// song; the page keeps its date, title and 播放全部 without it.
    private var dailySubtitle: LocalizedStringKey {
        if publicList { return "\(platform.displayName) · 公开榜单" }
        if platform == .qishui && !roaming { return "汽水音乐 · 默认推荐流" }
        return "\(platform.displayName)"
    }

    private var plainHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(dailySubtitle)
                Spacer(minLength: 4)
                if !roaming { Text(dateString) }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if !tracks.isEmpty, errorMessage == nil {
                HStack(spacing: 12) {
                    playAllButton
                    Spacer(minLength: 4)
                    Text("\(tracks.count) 首")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var bannerHeader: some View {
        ZStack(alignment: .bottomLeading) {
            CachedAsyncImage(url: tracks.first?.album.picUrl?.resizedImageURL(1024))
                .frame(height: 220)
                .frame(maxWidth: .infinity)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)

            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "calendar")
                            .font(.system(size: 26, weight: .medium))
                        Text(dateString)
                            .font(.system(size: 14, weight: .medium))
                            .opacity(0.85)
                    }
                    Text(title)
                        .font(.system(size: 30, weight: .bold))
                    Text(dailySubtitle)
                        .font(.system(size: 12))
                        .opacity(0.7)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)

                Spacer()

                playAllButton
            }
            .padding(20)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
    }

    private var playAllButton: some View {
        Button {
            player.play(tracks: tracks, source: receipt == nil ? .none : .daily, context: receipt)
        } label: {
            Label("播放全部", systemImage: "play.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(LinearGradient(colors: Theme.brandCardColors(platform),
                                           startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
                .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
        }
        .buttonStyle(.pressable)
        .disabled(tracks.isEmpty)
    }

    private var dateString: String {
        let fmt = DateFormatter()
        fmt.locale = .current
        fmt.setLocalizedDateFormatFromTemplate("MMMdEEEE")
        return fmt.string(from: .now)
    }

    @State private var loadingRequest = UUID()

    private func load(force: Bool = false) async {
        let request = UUID()
        loadingRequest = request
        let target = platform
        isLoading = tracks.isEmpty
        errorMessage = nil
        defer { if loadingRequest == request { isLoading = false } }

        do {
            let result = try await RecommendationSongLists.load(target, roaming: roaming, force: force)
            guard !Task.isCancelled, loadingRequest == request, platform == target else { return }
            tracks = result.tracks
            publicList = result.publicList
        } catch {
            if !Task.isCancelled, loadingRequest == request, tracks.isEmpty { errorMessage = "暂未取得该平台歌曲" }
        }
    }
}

@MainActor
enum RecommendationSongLists {
    struct Result {
        let tracks: [Track]
        let publicList: Bool
    }

    private struct Entry {
        let id: UUID
        let scope: String
        let day: Date
        let result: Task<Result, Error>
        var expires: Date = .distantFuture
    }

    private static var daily: [MusicPlatform: Entry] = [:]
    private static var day: Date { Calendar.current.startOfDay(for: Date()) }

    static func invalidateDailyCache() {
        daily.removeAll()
    }

    static func scope(for platform: MusicPlatform) -> String {
        switch platform {
        case .netease:
            if AccountStore.shared.hasAuthCookie { return AccountStore.shared.offlineScope ?? "active" }
            return SavedNeteaseSession.shared.homeAccountID.map(String.init) ?? "guest"
        case .qq: return QQMusicAuth.shared.homeAccountUin
        case .kugou, .qishui, .bodian, .spotify, .appleMusic: return ProviderPlatformOverride.homeScope(for: platform)
        }
    }

    static func load(_ platform: MusicPlatform, roaming: Bool, force: Bool = false) async throws -> Result {
        if roaming { return try await fetch(platform, roaming: true) }
        let scope = scope(for: platform)
        if !force, let existing = daily[platform], existing.scope == scope, existing.day == day, existing.expires > .now {
            return try await existing.result.value
        }
        let entry = Entry(id: UUID(), scope: scope, day: day, result: Task {
            let result = try await fetch(platform, roaming: false, force: force)
            guard scope == Self.scope(for: platform) else { throw CancellationError() }
            return result
        })
        daily[platform] = entry
        do {
            let result = try await entry.result.value
            if daily[platform]?.id == entry.id {
                if result.tracks.isEmpty { daily[platform] = nil }
                else if result.publicList { daily[platform]?.expires = .now.addingTimeInterval(300) }
            }
            return result
        } catch {
            if daily[platform]?.id == entry.id { daily[platform] = nil }
            throw error
        }
    }

    private static func fetch(_ target: MusicPlatform, roaming: Bool, force: Bool = false) async throws -> Result {
        let preferred: [Track]
        switch target {
        case .netease:
            preferred = (try? await MusicAPI.withNeteaseRecommendationSession {
                if roaming { return try await MusicAPI.personalFM(provider: .netease) }
                return try await MusicAPI.dailyRecommendSongs(provider: .netease)
            }) ?? []
        case .qq:
            preferred = roaming ? await QQMusicAuth.shared.fetchFMTracks() : await QQMusicAuth.shared.fetchDailyTracks(force: force)
        case .qishui:
            if roaming {
                preferred = (try? await ProviderPlatformOverride.runHome(as: .qishui) {
                    try await ExtraPlatformRouter.shared.qishuiSceneTracks(.defaultRecommendation)
                }) ?? []
            } else {
                preferred = (try? await qishuiDailyTracks(scope: ProviderPlatformOverride.homeScope(for: .qishui), force: force)) ?? []
            }
        case .kugou, .bodian, .spotify, .appleMusic:
            preferred = (try? await ProviderPlatformOverride.runHome(as: target) {
                try await ExtraPlatformRouter.shared.recommendations(fm: roaming)
            }) ?? []
        }
        if !preferred.isEmpty { return Result(tracks: preferred, publicList: false) }

        let id: Int?
        switch target {
        case .netease: id = roaming ? 19_723_756 : 3_778_678
        case .qq: id = nil // Its regular recommendation source is already public charts.
        case .kugou, .bodian, .qishui, .spotify, .appleMusic:
            id = try await ProviderPlatformOverride.runHome(as: target) {
                try await ExtraPlatformRouter.shared.topLists().first?.id
            }
        }
        let fallback = if let id {
            try await MusicAPI.playlistDetail(id: id, sourcePlatform: target).playlist.tracks
        } else {
            [Track]()
        }
        return Result(tracks: Array(fallback.prefix(30)), publicList: true)
    }

    private struct DailySnapshot: Codable {
        let day: Date
        let tracks: [Track]
    }

    private static func qishuiDailyTracks(scope: String, force: Bool) async throws -> [Track] {
        let day = Self.day
        let key = "home.qishui.daily.\(scope)"
        let defaults = UserDefaults.standard
        if !force, let data = defaults.data(forKey: key),
           let cached = try? JSONDecoder().decode(DailySnapshot.self, from: data), cached.day == day {
            cached.tracks.forEach { ExtraPlatformRouter.shared.restore($0) }
            return cached.tracks
        }
        var seen = Set<Int>()
        let fresh = try await ProviderPlatformOverride.runHome(as: .qishui) {
            try await ExtraPlatformRouter.shared.qishuiSceneTracks(.defaultRecommendation)
        }.filter { seen.insert($0.id).inserted }
        try Task.checkCancellation()
        guard ProviderPlatformOverride.homeScope(for: .qishui) == scope else { throw CancellationError() }
        if !fresh.isEmpty, let data = try? JSONEncoder().encode(DailySnapshot(day: day, tracks: fresh)) {
            defaults.set(data, forKey: key)
        }
        return fresh
    }
}
