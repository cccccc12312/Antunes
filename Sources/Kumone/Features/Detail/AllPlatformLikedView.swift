import SwiftUI
#if os(iOS)
import UIKit
#endif

/// One saved account's 「我喜欢」 playlist, normalized for cross-platform display.
struct LikedCollectionAccount: Identifiable {
    let id: String
    let platform: MusicPlatform
    let nickname: String
    let avatarURL: String?
    let tracks: [Track]
    let error: String?

    var subtitle: String {
        platform.displayName + (error == nil ? "" : " · 同步失败")
    }
}

@MainActor
final class AllPlatformLikedModel: ObservableObject {
    static let shared = AllPlatformLikedModel()
    private static let selectedKeyStorage = "allPlatformLiked.selectedKey"
    @Published private(set) var accounts: [LikedCollectionAccount] = []
    @Published private(set) var errors: [String] = []
    @Published private(set) var isLoading = false
    @Published private(set) var selectedKey: String = UserDefaults.standard.string(forKey: "allPlatformLiked.selectedKey") ?? "all"

    private var hasLoaded = false
    private var loadTask: Task<Void, Never>?

    func select(_ key: String) {
        let next = key == "all" || accounts.contains(where: { $0.id == key }) ? key : "all"
        selectedKey = next
        UserDefaults.standard.set(next, forKey: Self.selectedKeyStorage)
    }

    var effectiveKey: String {
        selectedKey == "all" || accounts.contains(where: { $0.id == selectedKey })
            ? selectedKey : "all"
    }

    var selectedTracks: [Track] {
        tracks(for: effectiveKey)
    }

    /// 列表行缩略图：跟随当前选中账号/平台列表的第一首歌。
    var rowCoverURL: URL? {
        selectedTracks.first?.album.picUrl?.resizedImageURL(160)
    }

    var allTracks: [Track] {
        var seen = Set<String>()
        var result: [Track] = []
        for account in accounts {
            for track in account.tracks {
                let key = "\(account.platform.rawValue):\(track.id)"
                if seen.insert(key).inserted { result.append(track) }
            }
        }
        return result
    }

    func tracks(for key: String) -> [Track] {
        guard key != "all" else { return allTracks }
        return accounts.first(where: { $0.id == key })?.tracks ?? []
    }

    /// Returns the target account's liked entries that correspond to `track`.
    /// `nil` means membership is unknown (not synced yet or the account's
    /// library failed to load), which callers must not treat as “not liked”.
    func likedEntries(for accountKey: String, matching track: Track) -> [Track]? {
        guard let collection = accounts.first(where: { $0.id == accountKey }),
              collection.error == nil else { return nil }
        let origin = CrossPlatformTrackMatcher.originPlatform(for: track)
        if origin == collection.platform {
            return collection.tracks.filter { $0.id == track.id }
        }
        switch CrossPlatformTrackMatcher.rank(track, collection.tracks, collection.platform) {
        case .unique(let match):
            return [match]
        case .multiple(let matches):
            return matches
        case .samePlatform, .noCopyright, .notFound, .searchFailed:
            return []
        }
    }

    func account(for key: String) -> LikedCollectionAccount? {
        guard key != "all" else { return nil }
        return accounts.first(where: { $0.id == key })
    }

    func tracksForCarPlay() async -> [Track] {
        if !isLoading { load(force: true) }
        await loadTask?.value
        return allTracks
    }

    func load(force: Bool = false) {
        guard force || (!isLoading && !hasLoaded) else { return }
        let saved = PlaybackSources.shared.savedAccounts()
        isLoading = true
        if force { errors = [] }

        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let results = await withTaskGroup(of: AccountLoad.self, returning: [AccountLoad].self) { group in
                for account in saved {
                    group.addTask { await AllPlatformLikedModel.load(account) }
                }
                var gathered: [AccountLoad] = []
                for await result in group { gathered.append(result) }
                return gathered
            }
            guard let self, !Task.isCancelled else { return }

            let order = Dictionary(uniqueKeysWithValues: MusicPlatform.allCases.enumerated().map { ($1, $0) })
            let savedOrder = Dictionary(uniqueKeysWithValues: saved.enumerated().map { ($1.key, $0) })
            let loaded = results.map { result in
                LikedCollectionAccount(
                    id: result.account.key,
                    platform: result.platform,
                    nickname: result.nickname,
                    avatarURL: result.avatarURL,
                    tracks: result.tracks ?? [],
                    error: result.error
                )
            }.sorted {
                let lhs = order[$0.platform, default: 0]
                let rhs = order[$1.platform, default: 0]
                if lhs != rhs { return lhs < rhs }
                return savedOrder[$0.id, default: .max] < savedOrder[$1.id, default: .max]
            }

            if self.selectedKey != "all", !loaded.contains(where: { $0.id == self.selectedKey }) {
                self.selectedKey = "all"
            }
            self.accounts = loaded
            self.errors = results.compactMap(\.error)
            self.isLoading = false
            self.hasLoaded = true
        }
    }

    private struct AccountLoad: @unchecked Sendable {
        let account: SavedPlaybackAccount
        let platform: MusicPlatform
        let nickname: String
        let avatarURL: String?
        let tracks: [Track]?
        let error: String?
    }

    @MainActor
    private static func load(_ account: SavedPlaybackAccount) async -> AccountLoad {
        let platform = MusicPlatform(rawValue: account.platform.rawValue) ?? .netease
        let profile = profile(for: account, platform: platform)
        do {
            let tracks: [Track]
            switch platform {
            case .netease:
                tracks = try await neteaseLiked(account)
            case .qq:
                guard let rows = await QQMusicAuth.shared.likedPlaylistTracks(
                    credentials: account.credentials, uin: account.id
                ) else { throw LikedLoadError.missingPlaylist }
                tracks = unique(rows, platform: .qq)
            case .kugou:
                let api = KugouMusicAPI(playlistCredentials: account.credentials)
                let lists = await api.createdPlaylists(credentials: account.credentials)
                guard let liked = lists.first(where: { isLikedName($0.name) }) else {
                    throw LikedLoadError.missingPlaylist
                }
                let songs = try await api.playlistSongs(playlist: liked)
                tracks = unique(ExtraPlatformRouter.shared.tracks(songs), platform: .kugou)
            case .qishui:
                let lists = await QishuiMusicAPI.shared.createdPlaylists(credentials: account.credentials)
                guard let liked = lists.first(where: {
                    $0.qishui?.type == 1 || isLikedName($0.name)
                }), let reference = liked.qishui else { throw LikedLoadError.missingPlaylist }
                let songs = try await QishuiMusicAPI.shared.playlistSongs(
                    reference, credentials: account.credentials
                )
                tracks = unique(ExtraPlatformRouter.shared.tracks(songs), platform: .qishui)
            case .bodian:
                guard let favorites = try await BodianMusicAPI.shared.favoritesPlaylist(
                    account: account.credentials
                ), let reference = favorites.bodian else { throw LikedLoadError.missingPlaylist }
                let (_, songs) = try await BodianMusicAPI.shared.playlistDetail(
                    reference, account: account.credentials
                )
                tracks = unique(ExtraPlatformRouter.shared.tracks(songs), platform: .bodian)
            case .spotify:
                try SpotifyMusicAPI.shared.restore(account.credentials)
                let songs = try await SpotifyMusicAPI.shared.getLikedSongs()
                tracks = unique(ExtraPlatformRouter.shared.tracks(songs), platform: .spotify)
            case .appleMusic:
                AppleMusicAPI.shared.restore(account.credentials)
                let songs = try await AppleMusicAPI.shared.getLikedSongs(credentials: account.credentials)
                tracks = unique(ExtraPlatformRouter.shared.tracks(songs), platform: .appleMusic)
            }
            return AccountLoad(account: account, platform: platform, nickname: profile.name,
                               avatarURL: profile.avatar, tracks: tracks, error: nil)
        } catch {
            let message = describe(error)
            return AccountLoad(account: account, platform: platform, nickname: profile.name,
                               avatarURL: profile.avatar, tracks: nil,
                               error: "\(profile.name)（\(platform.displayName)）：\(message)")
        }
    }

    @MainActor
    private static func neteaseLiked(_ account: SavedPlaybackAccount) async throws -> [Track] {
        guard let uid = Int(account.id), uid > 0 else { throw LikedLoadError.invalidAccount }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 25
        let client = MusicClient(configuration: configuration, persistsCookies: false)
        client.setCookies(account.credentials)
        guard let binding = client.authenticationFingerprint else { throw LikedLoadError.invalidAccount }

        // 与 Android 的 allAccountLiked 保持一致：直接读取「我喜欢的音乐」
        // 歌单详情，并以歌单的 trackIds 作为最终顺序。`/song/like/get`
        // 返回的 id 顺序不保证与歌单一致，不能作为列表展示顺序。
        let playlistData = try await client.eapi(
            "/user/playlist",
            ["uid": uid, "limit": 2000, "offset": 0],
            requiringAuthentication: binding
        )
        let playlists = try client.decoded(MusicAPI.UserPlaylistsResponse.self, from: playlistData).playlist
        guard let liked = playlists.first(where: { $0.specialType == 5 })
            ?? playlists.first(where: { isLikedName($0.name) }) else {
            throw LikedLoadError.missingPlaylist
        }
        let detailData = try await client.eapi(
            "/v6/playlist/detail",
            ["id": liked.id, "n": 100_000, "s": 8],
            requiringAuthentication: binding
        )
        let detail = try client.decoded(MusicAPI.PlaylistDetailResponse.self, from: detailData).playlist
        let orderedIDs = detail.trackIds.map(\.id).filter { $0 > 0 }
        var byID: [Int: Track] = [:]
        for track in detail.tracks { byID[track.id] = track }

        let missing = orderedIDs.filter { byID[$0] == nil }
        var offset = 0
        while offset < missing.count {
            try Task.checkCancellation()
            let batch = Array(missing[offset..<min(offset + 200, missing.count)])
            let c = "[" + batch.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            let batchData = try await client.eapi(
                "/v3/song/detail", ["c": c], requiringAuthentication: binding
            )
            let page = try client.decoded(MusicAPI.SongDetailResponse.self, from: batchData)
            for track in page.songs where byID[track.id] == nil { byID[track.id] = track }
            offset += 200
        }
        if !orderedIDs.isEmpty {
            return unique(orderedIDs.compactMap { byID[$0] }, platform: .netease)
        }
        return unique(detail.tracks, platform: .netease)
    }

    @MainActor
    static func profile(for account: SavedPlaybackAccount,
                                platform: MusicPlatform) -> (name: String, avatar: String?) {
        switch platform {
        case .netease:
            if let saved = AccountStore.shared.savedAccounts.first(where: { String($0.id) == account.id }) {
                return (saved.nickname, saved.avatarUrl)
            }
        case .qq:
            if let saved = QQMusicAuth.shared.savedAccounts.first(where: { $0.id == account.id }) {
                return (saved.nickname, saved.avatarURL.isEmpty ? nil : saved.avatarURL)
            }
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            if let saved = ExtraPlatformAuthStore.shared.savedAccounts.first(where: { $0.id == account.id }) {
                return (saved.nickname, saved.avatarURL.isEmpty ? nil : saved.avatarURL)
            }
        }
        let suffix = account.id.split(separator: ":").last.map(String.init) ?? ""
        let fallback = suffix.isEmpty ? "\(platform.shortBadge) 用户" : "\(platform.shortBadge) 用户 \(suffix)"
        return (fallback, nil)
    }

    private static func unique(_ tracks: [Track], platform: MusicPlatform) -> [Track] {
        var seen = Set<Int>()
        return tracks.filter { seen.insert($0.id).inserted }
    }

    static func isLikedName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["我喜欢", "我喜欢的音乐", "我的喜欢", "喜欢的音乐"].contains(trimmed)
    }

    private static func describe(_ error: Error) -> String {
        if error is DecodingError { return String(localized: "返回数据无法识别", bundle: AppLanguage.bundle) }
        let text = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? String(localized: "同步失败", bundle: AppLanguage.bundle) : text
    }

    private enum LikedLoadError: LocalizedError {
        case missingPlaylist
        case invalidAccount

        var errorDescription: String? {
            switch self {
            case .missingPlaylist: return String(localized: "未找到「我喜欢」歌单或登录已失效", bundle: AppLanguage.bundle)
            case .invalidAccount: return String(localized: "账号凭证不足，请重新登录", bundle: AppLanguage.bundle)
            }
        }
    }
}

struct AllPlatformLikedView: View {
    @ObservedObject private var model = AllPlatformLikedModel.shared
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @State private var showAccountPicker = false
    @State private var showSearch = false
    @State private var resultsFocused = false
    @State private var searchText = ""
    @AppStorage("allLikedInCreated") private var allLikedInCreated = false
    @AppStorage("libraryShowsCreatedPlaylists") private var libraryShowsCreatedPlaylists = true
    #if os(iOS)
    private var coverPreference = CollectionCoverPreference()
    #endif

    private var effectiveKey: String {
        model.effectiveKey
    }

    private var selectedTracks: [Track] {
        model.selectedTracks
    }

    private var filteredTracks: [Track] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return selectedTracks }
        return selectedTracks.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.artistNames.localizedCaseInsensitiveContains(query)
                || $0.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    private var selectorTitle: String {
        guard effectiveKey != "all" else { return String(localized: "全部账号", bundle: AppLanguage.bundle) }
        return model.account(for: effectiveKey)?.nickname ?? String(localized: "全部账号", bundle: AppLanguage.bundle)
    }

    private var selectorSubtitle: String {
        guard effectiveKey != "all", let account = model.account(for: effectiveKey) else {
            return String(localized: "\(model.accounts.count) 个已登录账号 · 点按切换", bundle: AppLanguage.bundle)
        }
        if account.error != nil { return String(localized: "\(account.platform.displayName) · 同步失败", bundle: AppLanguage.bundle) }
        return String(localized: "\(account.platform.displayName) · \(selectedTracks.count) 首", bundle: AppLanguage.bundle)
    }

    private var selectedAccount: LikedCollectionAccount? {
        guard effectiveKey != "all" else { return nil }
        return model.account(for: effectiveKey)
    }

    private var allAccountsFailed: Bool {
        !model.accounts.isEmpty && model.accounts.allSatisfy { $0.error != nil }
    }

    #if os(iOS)
    private var collectionTitleText: String {
        String(localized: "全平台收藏", bundle: AppLanguage.bundle)
    }

    private var collectionAuthorText: String {
        String(localized: "本地聚合 · \(selectedTracks.count) 首", bundle: AppLanguage.bundle)
    }

    private var collectionDescriptionText: String {
        String(localized: "自动汇总所有已登录账号的收藏歌曲，可分别查看各账号。", bundle: AppLanguage.bundle)
    }

    private var collectionSearchLabelText: String {
        String(localized: "在全平台收藏内查找", bundle: AppLanguage.bundle)
    }

    private func coverFlowItems(for style: CollectionGradientStyle) -> [CoverFlowStripItem] {
        guard style == .coverFlow else { return [] }
        return filteredTracks.map { track in
            CoverFlowStripItem(
                id: String(track.id),
                coverURL: track.album.picUrl?.resizedImageURL(768),
                title: track.name,
                subtitle: track.artistNames
            )
        }
    }

    private func openCoverFlow(at index: Int) {
        guard filteredTracks.indices.contains(index) else { return }
        play(startingAt: filteredTracks[index])
    }

    private func toggleCollectionSearch() {
        showSearch.toggle()
        if !showSearch { searchText = "" }
    }

    @ViewBuilder
    private var likedTools: some View {
        HStack(spacing: 8) {
            accountSelector
            if allLikedInCreated { allLikedMoveButton }
        }
    }

    private func gradientContent(width: CGFloat, leftWidth: CGFloat?, gradientStyle: CollectionGradientStyle) -> AnyView {
        let items: [CoverFlowStripItem] = coverFlowItems(for: gradientStyle)
        let openFlow: (Int) -> Void = { openCoverFlow(at: $0) }
        let playAction: () -> Void = { playAll() }
        let shuffleAction: () -> Void = { shuffleAll() }
        let searchAction: () -> Void = { toggleCollectionSearch() }
        let titleText: String = collectionTitleText
        let authorText: String = collectionAuthorText
        let descriptionText: String = collectionDescriptionText
        let searchLabelText = LocalizedStringKey(collectionSearchLabelText)
        let searchBinding: Binding<String> = $searchText
        let searchActiveBinding: Binding<Bool> = $showSearch
        let toolsView = AnyView(likedTools)
        let rowsView = AnyView(rowsContent)
        let page = GradientCollectionPage<AnyView, AnyView>(
            width: width,
            landscapeLeftWidth: leftWidth,
            coverURL: coverURL,
            style: gradientStyle,
            portraitSquareCover: true,
            coverFlowItems: items,
            coverFlowOpen: openFlow,
            title: titleText,
            author: authorText,
            description: descriptionText,
            canPlay: !selectedTracks.isEmpty,
            play: playAction,
            shuffle: shuffleAction,
            searchLabel: searchLabelText,
            search: searchAction,
            floatingSearchText: searchBinding,
            floatingSearchActive: searchActiveBinding,
            floatingSearchPlaceholder: "搜索歌曲 / 歌手 / 专辑",
            tools: { toolsView },
            rows: { rowsView }
        )
        return AnyView(page)
    }
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geo in
                let isLandscape = HomeView.splitsLandscape(geo.size)
                let leftWidth = isLandscape ? max(240, min(420, geo.size.width * 0.42)) : nil
                let styleRaw = coverPreference.style(landscape: geo.size.width > geo.size.height)
                let gradientStyle = CollectionGradientStyle(rawValue: styleRaw)
                Group {
                    if let gradientStyle {
                        gradientContent(width: geo.size.width, leftWidth: leftWidth, gradientStyle: gradientStyle)
                    } else if showSearch {
                        LocalPlaylistSearchResults(text: $searchText, presented: $showSearch, focused: $resultsFocused, hint: "搜索歌曲 / 歌手 / 专辑") {
                            rowsContent
                        }
                    } else {
                        classicContent
                    }
                }
                .onChange(of: showSearch) { visible in
                    resultsFocused = visible && gradientStyle == nil
                }
                .onChange(of: gradientStyle) { _ in resultsFocused = false }
                .navigationTitle(gradientStyle == nil && !showSearch ? collectionTitleText : "")
                .toolbar {
                    if gradientStyle != nil && leftWidth == nil {
                        GlassToolbarItem {
                            Button {
                                toggleCollectionSearch()
                            } label: {
                                Label("在歌单内查找", systemImage: "magnifyingglass")
                            }
                            .accessibilityIdentifier("playlistSearchButton")
                        }
                    }
                }
                .toolbarBackground(gradientStyle != nil ? .hidden : .automatic, for: .navigationBar)
            }
            #else
            classicContent
            #endif
        }
        #if os(macOS)
        .navigationTitle("全平台收藏")
        #endif
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    glassBackButton
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    glassBackButton
                }
            }
        }
        .playlistEdgeBackOnIOS16()
        .background(InteractivePopGestureEnabler().frame(width: 0, height: 0))
        #endif
        .task { model.load() }
        .sheet(isPresented: $showAccountPicker) {
            LikedAccountPickerView(
                accounts: model.accounts,
                errors: model.errors,
                selection: Binding(
                    get: { effectiveKey },
                    set: { key in
                        model.select(key)
                        searchText = ""
                    }
                ),
                totalCount: model.allTracks.count
            )
        }
    }

    private var coverURL: URL? {
        filteredTracks.first?.album.picUrl?.resizedImageURL(1200)
    }

    private var accountSelector: some View {
        Button {
            showAccountPicker = true
        } label: {
            HStack(spacing: 10) {
                if let account = selectedAccount {
                    LikedAccountAvatar(urlString: account.avatarURL, symbol: "person.crop.circle.fill")
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(Theme.accent)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(selectorTitle)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    if effectiveKey == "all" {
                        Text(selectorSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(selectedAccount?.error == nil ? "\(selectedTracks.count) 首" : "同步失败")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .compatGlass(interactive: true, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择已登录账号")
    }

    #if os(iOS)
    private var glassBackButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .compatGlass(interactive: true, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回上一页")
    }
    #endif

    @ViewBuilder
    private var allLikedMoveButton: some View {
        if allLikedInCreated {
            Button {
                allLikedInCreated = false
                ToastCenter.shared.show("已移回本地聚合")
            } label: {
                Text("移回本地")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .compatGlass(interactive: true, in: Capsule())
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("将全平台收藏移回本地聚合")
        }
    }

    @ViewBuilder
    private var rowsContent: some View {
        VStack(spacing: 12) {
            #if os(macOS)
            if showSearch {
                TextField("搜索歌曲 / 歌手 / 专辑", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 16)
            }
            #endif
            if model.isLoading && model.accounts.isEmpty {
                ProgressView("正在读取各平台收藏…")
                    .padding(.vertical, 40)
            } else if !model.isLoading && model.accounts.isEmpty && model.errors.isEmpty {
                EmptyStateView(
                    icon: "heart",
                    title: "还没有可汇总的收藏",
                    subtitle: "登录任一平台账号后，这里会汇总各账号的收藏歌曲。"
                )
                .padding(.vertical, 32)
            } else if filteredTracks.isEmpty {
                EmptyStateView(
                    icon: "heart",
                    title: textFieldEmptyTitle,
                    subtitle: textFieldEmptySubtitle
                )
                .padding(.vertical, 32)
            } else {
                TrackListView(
                    tracks: filteredTracks,
                    source: .none, origin: queueOrigin,
                    context: .playlist(id: 0, name: "全平台收藏")
                )
                .environment(\.savedRemovals) { track in
                    let saved = PlaybackSources.shared.savedAccounts()
                    let origin = selectedAccount?.platform ?? model.accounts.first {
                        $0.tracks.contains(track)
                    }?.platform
                    return model.accounts.compactMap { collection -> SavedRemoval? in
                        guard collection.platform == origin,
                              selectedAccount == nil || selectedAccount?.id == collection.id,
                              let owned = collection.tracks.first(where: { $0.id == track.id }),
                              let owner = saved.first(where: { $0.key == collection.id }) else { return nil }
                        return SavedRemoval(platform: collection.platform, accountID: owner.id,
                                            accountName: collection.nickname, playlistName: "我喜欢的音乐", track: owned)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset - 10)
            }
            if !model.errors.isEmpty {
                errorDisclosure
                    .padding(.horizontal, 16)
            }
        }
    }

    private var textFieldEmptyTitle: LocalizedStringKey {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { return "没有匹配的歌曲" }
        if selectedAccount?.error != nil || allAccountsFailed { return "暂时读取不到收藏" }
        if model.accounts.isEmpty && !model.errors.isEmpty { return "暂时读取不到收藏" }
        if effectiveKey == "all" { return "还没有可汇总的收藏" }
        return "这个账号还没有收藏歌曲"
    }

    private var textFieldEmptySubtitle: LocalizedStringKey? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { return "换一个关键词试试" }
        if selectedAccount?.error != nil {
            return "这个账号同步失败，展开下方失败原因或重新同步试试"
        }
        if allAccountsFailed {
            return "展开下方失败原因，或重新同步试试"
        }
        if model.accounts.isEmpty && !model.errors.isEmpty {
            return "展开下方失败原因，或重新同步试试"
        }
        return nil
    }

    private var errorDisclosure: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(model.errors.enumerated()), id: \.offset) { _, message in
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button {
                    model.load(force: true)
                } label: {
                    Label("重新同步", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isLoading)
            }
            .padding(.top, 6)
        } label: {
            Label("\(model.errors.count) 个账号同步失败", systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var classicContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 16) {
                    Group {
                        if let url = coverURL {
                            CachedAsyncImage(url: url, animated: false) {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Theme.accent.opacity(0.14))
                            }
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Theme.accent.opacity(0.14))
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 34))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .frame(width: 112, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("全平台收藏")
                            .font(.title3.bold())
                        Text("自动汇总所有已登录账号的收藏歌曲，可分别查看各账号。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                // 封面与文案占满整行后，操作按钮单独放一行。原先按钮挤在右侧
                // 文案栏里，「随机播放」在较窄的 iPhone 上会被压成两行。
                HStack(spacing: 8) {
                    Button { playAll() } label: {
                        Label("播放全部", systemImage: "play.fill")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(selectedTracks.isEmpty)
                    Button { shuffleAll() } label: {
                        Label("随机播放", systemImage: "shuffle")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(selectedTracks.isEmpty)
                    Button { showSearch.toggle() } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button { model.load(force: true) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isLoading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                HStack(spacing: 8) {
                    accountSelector
                    allLikedMoveButton
                }
                .padding(.horizontal, 16)
                rowsContent
                PlayerClearanceSpacer()
            }
            .padding(.bottom, 24)
        }
    }

    private var queueOrigin: QueuePlaylistOrigin {
        QueuePlaylistOrigin(platform: selectedAccount?.platform.displayName ?? String(localized: "本地聚合", bundle: AppLanguage.bundle), name: String(localized: "全平台收藏", bundle: AppLanguage.bundle), target: .liked)
    }

    private func playAll() {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none, origin: queueOrigin, context: .playlist(id: 0, name: String(localized: "全平台收藏", bundle: AppLanguage.bundle)))
    }

    private func shuffleAll() {
        let tracks = selectedTracks
        guard !tracks.isEmpty else { return }
        player.playShuffled(tracks: tracks, source: .none, origin: queueOrigin, context: .playlist(id: 0, name: "全平台收藏"))
    }

    private func play(startingAt track: Track) {
        let tracks = selectedTracks
        guard tracks.contains(where: { $0.id == track.id }) else { return }
        player.play(tracks: tracks, source: .none, origin: queueOrigin, startAt: track,
                    context: .playlist(id: 0, name: "全平台收藏"))
    }
}

#if os(iOS)
/// 自绘返回按钮隐藏系统返回键后，保留系统边缘右滑返回。
private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { Controller() }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}

    private final class Controller: UIViewController, UIGestureRecognizerDelegate {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigationController?.interactivePopGestureRecognizer?.delegate = self
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }
    }
}
#endif

private struct LikedAccountPickerView: View {
    let accounts: [LikedCollectionAccount]
    let errors: [String]
    @Binding var selection: String
    let totalCount: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selection = "all"
                        dismiss()
                    } label: {
                        row(
                            title: "全部账号",
                            subtitle: "\(accounts.count) 个已登录账号",
                            countText: "\(totalCount) 首",
                            selected: selection == "all"
                        ) {
                            ZStack {
                                Circle().fill(Color.pink.opacity(0.14))
                                Image(systemName: "heart.fill")
                                    .foregroundStyle(.pink)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                Section("已登录账号") {
                    ForEach(accounts) { account in
                        Button {
                            selection = account.id
                            dismiss()
                        } label: {
                            row(
                                title: account.nickname,
                                subtitle: account.subtitle,
                                countText: account.error == nil ? "\(account.tracks.count) 首" : "同步失败",
                                selected: selection == account.id
                            ) {
                                LikedAccountAvatar(
                                    urlString: account.avatarURL,
                                    symbol: "person.fill"
                                )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                if !errors.isEmpty {
                    Section("同步失败详情") {
                        ForEach(Array(errors.enumerated()), id: \.offset) { _, message in
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("选择已登录账号")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func row<Avatar: View>(title: String, subtitle: String, countText: String,
                                   selected: Bool,
                                   @ViewBuilder avatar: () -> Avatar) -> some View {
        HStack(spacing: 12) {
            avatar()
                .frame(width: 38, height: 38)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(countText)
                .font(.caption)
                .foregroundStyle(.secondary)
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.accent)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct LikedAccountAvatar: View {
    let urlString: String?
    let symbol: String

    var body: some View {
        if let urlString, !urlString.isEmpty {
            CachedAsyncImage(url: urlString.resizedImageURL(120), animated: false)
        } else {
            ZStack {
                Circle().fill(Theme.accent.opacity(0.14))
                Image(systemName: symbol)
                    .foregroundStyle(Theme.accent)
            }
        }
    }
}
