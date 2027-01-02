import Foundation

/// One created playlist that belongs to a saved account other than the active one.
struct OtherAccountPlaylist: Identifiable, Hashable {
    let playlist: PlaylistSummary
    let platform: MusicPlatform
    let accountID: String
    let accountName: String

    @MainActor private func credentials() throws -> [String: String] {
        guard let saved = PlaybackSources.shared.savedAccounts().first(where: {
            $0.platform.platform == platform && $0.id == accountID
        }), !saved.credentials.isEmpty else { throw NeteaseAPIError.needLogin }
        return saved.credentials
    }

    @MainActor func detail() async throws -> MusicAPI.PlaylistDetailResponse {
        let cookies = try credentials()
        if platform.isExtraPlatform {
            return try await ProviderPlatformOverride.run(as: platform) {
                try await ExtraPlatformRouter.shared.playlistDetail(id: playlist.id, sourcePlatform: platform,
                                                                    ownerCredentials: cookies)
            }
        }
        guard platform == .netease else { throw MusicProviderError.unsupported }
        let client = MusicClient(configuration: .ephemeral, persistsCookies: false)
        _ = client.setCookies(cookies)
        guard let binding = client.authenticationFingerprint else { throw NeteaseAPIError.needLogin }
        let data = try await client.eapi("/v6/playlist/detail", ["id": playlist.id, "n": 100_000, "s": 8],
                                         requiringAuthentication: binding)
        let response = try client.decoded(MusicAPI.PlaylistDetailResponse.self, from: data)
        guard response.playlist.id == playlist.id else { throw MusicProviderError.missingTrack }
        return response
    }

    @MainActor func songDetails(ids: [Int]) async throws -> MusicAPI.SongDetailResponse {
        guard platform == .netease, !ids.isEmpty else {
            return try await MusicAPI.songDetails(ids: ids, sourcePlatform: platform)
        }
        let client = MusicClient(configuration: .ephemeral, persistsCookies: false)
        _ = client.setCookies(try credentials())
        guard let binding = client.authenticationFingerprint else { throw NeteaseAPIError.needLogin }
        let songs = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        let data = try await client.eapi("/v3/song/detail", ["c": songs], requiringAuthentication: binding)
        return try client.decoded(MusicAPI.SongDetailResponse.self, from: data)
    }

    /// 行身份必须带平台，否则不同平台/不同账号可能出现相同数字 id，
    /// 在同一个 List Section 里会与自身歌单撞 id，SwiftUI 直接把行吞掉。
    var id: String { "\(platform.rawValue):\(accountID):\(playlist.id)" }
    /// 同一平台下同一歌单只保留一次（两个账号订阅到同一份歌单时）。
    var playlistKey: String { "\(platform.rawValue):\(playlist.id)" }
}

/// Loads "创建的歌单" from the other saved accounts (实时同步账号), so the library can show
/// every platform's own playlists in one place. Every request uses the saved account's own
/// credentials; the active session is never touched or switched.
@MainActor
final class OtherAccountPlaylistsModel: ObservableObject {
    @Published private(set) var playlists: [OtherAccountPlaylist] = []
    /// QQ 账号的歌单：走 QQ 自己的歌曲通道，单独成组渲染。
    @Published private(set) var qqRows: [QqRow] = []

    struct QqRow: Identifiable, Hashable {
        let playlist: QQMusicAuth.SavedPlaylistRow
        let accountID: String
        let accountName: String
        var id: String { "\(accountID)|\(playlist.id)" }
    }
    @Published private(set) var isLoading = false

    private var loadedSignature = ""

    /// 每个已存账号一个开关：被关掉的账号不参与取数。
    nonisolated static func scopeKey(platform: MusicPlatform, accountID: String) -> String {
        "\(platform.rawValue):\(accountID)"
    }

    nonisolated static func hiddenScopes(from raw: String) -> Set<String> {
        Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// 剔除与自己重复的行。当前账号偶尔也会被列进「其他账号」（会话指纹刷新的瞬间
    /// `authenticatedAccountID` 为 nil），同一份歌单出现两次会让 List 的行 identity
    /// 撞车，SwiftUI 直接把整行吞掉；所以取数之后、渲染之前必须按 id 去一次。
    /// - Parameter ownPlatform: 自己的歌单只属于当前平台；不带平台地按 id 去重，
    ///   会把别的平台里数字 id 恰好相同的歌单一起吞掉（表现为「创建的歌单只剩本平台」）。
    nonisolated static func excludingOwn(_ rows: [OtherAccountPlaylist],
                                         ownPlaylistIDs: Set<Int>,
                                         ownPlatform: MusicPlatform? = nil) -> [OtherAccountPlaylist] {
        guard !ownPlaylistIDs.isEmpty else { return rows }
        return rows.filter { row in
            guard ownPlatform == nil || row.platform == ownPlatform else { return true }
            return !ownPlaylistIDs.contains(row.playlist.id)
        }
    }

    nonisolated static func excludingOwnQQ(_ rows: [QqRow],
                                           ownPlaylistIDs: Set<String>) -> [QqRow] {
        guard !ownPlaylistIDs.isEmpty else { return rows }
        return rows.filter { !ownPlaylistIDs.contains($0.playlist.id) }
    }

    /// 当前正在使用的那个账号（`<platform>:<accountID>`）。只排除它本人，同平台的其他账号照常展示。
    nonisolated static func activeAccountKey(platform: MusicPlatform, accountID: String?) -> String? {
        guard let accountID, !accountID.isEmpty else { return nil }
        return scopeKey(platform: platform, accountID: accountID)
    }

    /// - Parameter force: 忽略签名缓存强制重取。横竖屏切换时用，避免上一次
    ///   在半成品状态下写下的缓存把整块「创建的歌单」锁死成只有当前平台。
    func reload(enabled: Bool, hiddenScopes: Set<String>, excludingAccountKey: String?,
                signature: String, force: Bool = false) async {
        guard enabled else {
            playlists = []
            qqRows = []
            loadedSignature = signature + "|off"
            return
        }
        guard force || signature != loadedSignature else { return }
        isLoading = true
        defer { isLoading = false }

        var rows: [OtherAccountPlaylist] = []
        var qqAccumulated: [QqRow] = []
        for account in PlaybackSources.shared.savedAccounts() {
            guard !account.id.isEmpty else { continue }
            let platform = account.platform.platform
            if let excludingAccountKey, account.key == excludingAccountKey { continue }
            guard !hiddenScopes.contains(Self.scopeKey(platform: platform, accountID: account.id)) else { continue }
            if platform == .qq {
                let listed = await QQMusicAuth.shared.createdPlaylists(credentials: account.credentials, uin: account.id)
                qqAccumulated += listed.map { QqRow(playlist: $0, accountID: account.id, accountName: account.id) }
                continue
            }
            let listed = await Self.createdPlaylists(platform: platform,
                                                    accountID: account.id,
                                                    credentials: account.credentials)
            rows += listed.map {
                OtherAccountPlaylist(playlist: $0,
                                     platform: platform,
                                     accountID: account.id,
                                     accountName: account.id)
            }
            if rows.count >= 120 { break }
        }
        var seen = Set<String>()
        playlists = rows.filter { seen.insert($0.playlistKey).inserted }
        qqRows = qqAccumulated
        // 被取消（切横竖屏时 .task 会中断）或一个账号都没取到，就不要把签名记成「已加载」，
        // 否则同签名的后续调用会直接 return，界面一直是空的。
        if Task.isCancelled { return }
        let hadAccounts = !PlaybackSources.shared.savedAccounts().isEmpty
        loadedSignature = (rows.isEmpty && qqAccumulated.isEmpty && hadAccounts) ? "" : signature
    }

    private static func createdPlaylists(platform: MusicPlatform,
                                         accountID: String,
                                         credentials: [String: String]) async -> [PlaylistSummary] {
        switch platform {
        case .netease:
            return await netease(accountID: accountID, credentials: credentials)
        case .kugou:
            let raw = await KugouMusicAPI.shared.createdPlaylists(credentials: credentials)
            return await MainActor.run { register(raw) }
        case .qishui:
            let raw = await QishuiMusicAPI.shared.createdPlaylists(credentials: credentials)
            return await MainActor.run { register(raw) }
        case .bodian:
            let raw = await BodianMusicAPI.shared.createdPlaylists(credentials: credentials)
            return await MainActor.run { register(raw) }
        case .spotify:
            let raw = (try? await SpotifyMusicAPI.shared.getUserPlaylists())?.filter { $0.isOwned == true && $0.spotify?.isLiked != true } ?? []
            return await MainActor.run { register(raw) }
        case .appleMusic:
            let raw = (try? await AppleMusicAPI.shared.getUserPlaylists(credentials: credentials))?.filter { $0.isOwned == true } ?? []
            return await MainActor.run { register(raw) }
        case .qq:
            return []
        }
    }

    /// 「我喜欢」这类系统歌单不算创建的歌单，与安卓侧过滤规则保持一致。
    private static func isSystemPlaylist(_ item: ProviderPlaylist) -> Bool {
        if item.specialType == 5 { return true }
        let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // 「默认收藏」「在抖音收藏的音乐」是平台自带的收藏夹，不属于「创建的歌单」，
        // 与激活账号那边的归类保持一致。
        return name.isEmpty || name == "我喜欢" || name.contains("我喜欢")
            || name == "默认收藏" || QishuiMusicAPI.isDouyinCollected(name)
    }

    private static func register(_ raw: [ProviderPlaylist]) -> [PlaylistSummary] {
        raw.filter { !isSystemPlaylist($0) }
            .compactMap { try? ExtraPlatformRouter.shared.registerProviderPlaylist($0, owned: true) }
    }

    private static func netease(accountID: String, credentials: [String: String], favoritesOnly: Bool = false) async -> [PlaylistSummary] {
        guard let uid = Int(accountID), uid > 0,
              let token = credentials["MUSIC_U"], !token.isEmpty else { return [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        let client = MusicClient(configuration: configuration, persistsCookies: false)
        _ = client.setCookies(credentials)
        struct Response: Decodable { let playlist: [PlaylistSummary] }
        // 这里必须传这台 client 自己的会话指纹（SHA256(MUSIC_U)），不能写字面量 "MUSIC_U"：
        // `requiringAuthentication` 比的是 `sessionBinding` 指纹，字面量永远不相等 →
        // 请求直接被 CancellationError 丢掉，表现为「其他平台看得见、网易云歌单一条没有」。
        guard let binding = client.authenticationFingerprint,
              let data = try? await client.eapi("/user/playlist",
                                                ["uid": uid, "limit": 500, "offset": 0, "includeVideo": false],
                                                requiringAuthentication: binding),
              let response = try? client.decoded(Response.self, from: data) else { return [] }
        if favoritesOnly { return response.playlist.filter { $0.creator?.userId == uid && $0.isLikedSongsList } }
        let includeLiked = await MainActor.run { SettingsManager.shared.showLikedInCreated }
        return response.playlist.filter { $0.creator?.userId == uid && (includeLiked || !$0.isLikedSongsList) }
    }

    /// Resolves the account's own 「我喜欢」 playlist. For QQ, directory 201
    /// addresses the liked songs directly, so no playlist id is required.
    private static func favoritePlaylistTarget(platform: MusicPlatform,
                                               accountID: String,
                                               credentials: [String: String]) async throws -> (pid: String, dirid: Int) {
        switch platform {
        case .qq:
            return ("0", 201)
        case .netease:
            let lists = await netease(accountID: accountID, credentials: credentials, favoritesOnly: true)
            guard let liked = lists.first else { throw MusicProviderError.missingTrack }
            return (String(liked.id), 0)
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            let liked: ProviderPlaylist?
            if platform == .kugou {
                let api = KugouMusicAPI(playlistCredentials: credentials)
                let rows = await api.createdPlaylists(credentials: credentials)
                liked = rows.first { AllPlatformLikedModel.isLikedName($0.name) }
            } else if platform == .qishui {
                let rows = await QishuiMusicAPI.shared.createdPlaylists(credentials: credentials)
                liked = rows.first { $0.qishui?.type == 1 || AllPlatformLikedModel.isLikedName($0.name) }
            } else if platform == .spotify {
                let rows = (try? await SpotifyMusicAPI.shared.getUserPlaylists()) ?? []
                liked = rows.first { $0.spotify?.isLiked == true }
            } else if platform == .appleMusic {
                let rows = (try? await AppleMusicAPI.shared.getUserPlaylists(credentials: credentials)) ?? []
                liked = rows.first { AllPlatformLikedModel.isLikedName($0.name) } ?? rows.first
            } else {
                liked = try await BodianMusicAPI.shared.favoritesPlaylist(account: credentials)
            }
            guard let liked else { throw MusicProviderError.missingTrack }
            return (String(try ExtraPlatformRouter.shared.registerProviderPlaylist(liked, owned: true).id), 0)
        }
    }

    static func addFavorite(track: Track, platform: MusicPlatform, accountID: String) async throws {
        guard let target = PlaybackSources.shared.savedAccounts().first(where: {
            $0.id == accountID && $0.platform.platform == platform
        }) else { throw MusicProviderError.missingTrack }
        let (pid, dirid) = try await favoritePlaylistTarget(
            platform: platform, accountID: accountID, credentials: target.credentials
        )
        try await addTracks(platform: platform, accountID: accountID, playlistID: pid,
                            dirid: dirid, tracks: [track])
        PlaylistAddition(platform: platform, playlistID: pid, accountID: accountID, tracks: [track]).publish()
        AllPlatformLikedModel.shared.load(force: true)
    }

    /// Removes a track from another saved account's likable 「我喜欢」 playlist,
    /// using only that account's stored credentials.
    static func removeFavorite(track: Track, platform: MusicPlatform, accountID: String) async throws {
        guard let target = PlaybackSources.shared.savedAccounts().first(where: {
            $0.id == accountID && $0.platform.platform == platform
        }) else { throw MusicProviderError.missingTrack }
        let (pid, dirid) = try await favoritePlaylistTarget(
            platform: platform, accountID: accountID, credentials: target.credentials
        )
        try await removeTracks(platform: platform, accountID: accountID, playlistID: pid,
                               dirid: dirid, tracks: [track])
        AllPlatformLikedModel.shared.load(force: true)
    }

    static func addTracks(platform: MusicPlatform,
                          accountID: String,
                          playlistID: String,
                          dirid: Int,
                          tracks: [Track]) async throws {
        guard !tracks.isEmpty else { return }
        guard let account = await MainActor.run(body: {
            PlaybackSources.shared.savedAccounts().first {
                $0.platform.platform == platform && $0.id == accountID
            }
        }) else {
            throw NSError(domain: "OtherAccountPlaylists", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到该平台的已登录账号"])
        }
        switch platform {
        case .netease:
            guard let pid = Int(playlistID), pid > 0 else { throw MusicProviderError.missingTrack }
            let trackIDs = tracks.compactMap { $0.id > 0 ? $0.id : nil }
            guard !trackIDs.isEmpty else { throw MusicProviderError.missingTrack }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.timeoutIntervalForResource = 20
            let client = MusicClient(configuration: configuration, persistsCookies: false)
            _ = client.setCookies(account.credentials)
            guard let binding = client.authenticationFingerprint else {
                throw NeteaseAPIError.needLogin
            }
            let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
            let data = try await client.eapi("/playlist/manipulate/tracks",
                                             ["op": "add", "pid": pid, "trackIds": ids, "imme": "true"],
                                             requiringAuthentication: binding)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let code = obj["code"] as? Int, code != 200 {
                if code == 512 {
                    let doubled = "[" + (trackIDs + trackIDs).map(String.init).joined(separator: ",") + "]"
                    _ = try await client.eapi("/playlist/manipulate/tracks",
                                              ["op": "add", "pid": pid, "trackIds": doubled, "imme": "true"],
                                              requiringAuthentication: binding)
                    return
                }
                throw MusicAPIError.business(code: code, message: obj["message"] as? String)
            }
        case .qq:
            let songIDs = tracks.compactMap { $0.id > 0 ? $0.id : nil }
            let tid = Int(playlistID) ?? 0
            try await QQMusicAuth.shared.updateOtherAccountPlaylistTracks(
                uin: accountID,
                credentials: account.credentials,
                dirid: dirid,
                tid: tid,
                songIDs: songIDs,
                adding: true
            )
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            guard let pid = Int(playlistID) else { throw MusicProviderError.missingTrack }
            try await ExtraPlatformRouter.shared.addTracksForOtherAccount(
                platform: platform,
                playlistID: pid,
                tracks: tracks,
                credentials: account.credentials
            )
        }
    }

    static func removeTracks(platform: MusicPlatform,
                             accountID: String,
                             playlistID: String,
                             dirid: Int,
                             tracks: [Track]) async throws {
        guard !tracks.isEmpty else { return }
        guard let account = await MainActor.run(body: {
            PlaybackSources.shared.savedAccounts().first {
                $0.platform.platform == platform && $0.id == accountID
            }
        }) else {
            throw NSError(domain: "OtherAccountPlaylists", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到该平台的已登录账号"])
        }
        switch platform {
        case .netease:
            guard let pid = Int(playlistID), pid > 0 else { throw MusicProviderError.missingTrack }
            let trackIDs = tracks.compactMap { $0.id > 0 ? $0.id : nil }
            guard trackIDs.count == tracks.count else { throw MusicProviderError.missingTrack }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 12
            configuration.timeoutIntervalForResource = 20
            let client = MusicClient(configuration: configuration, persistsCookies: false)
            _ = client.setCookies(account.credentials)
            guard let binding = client.authenticationFingerprint else {
                throw NeteaseAPIError.needLogin
            }
            let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
            let data = try await client.eapi("/playlist/manipulate/tracks",
                                             ["op": "del", "pid": pid, "trackIds": ids, "imme": "true"],
                                             requiringAuthentication: binding)
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let code = obj["code"] as? Int else { throw URLError(.badServerResponse) }
            if code != 200 {
                throw MusicAPIError.business(code: code, message: obj["message"] as? String)
            }
        case .qq:
            let songIDs = tracks.compactMap { $0.id > 0 ? $0.id : nil }
            guard songIDs.count == tracks.count else { throw MusicProviderError.missingTrack }
            try await QQMusicAuth.shared.updateOtherAccountPlaylistTracks(
                uin: accountID,
                credentials: account.credentials,
                dirid: dirid,
                tid: Int(playlistID) ?? 0,
                songIDs: songIDs,
                adding: false
            )
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            guard let pid = Int(playlistID) else { throw MusicProviderError.missingTrack }
            try await ExtraPlatformRouter.shared.removeTracksForOtherAccount(
                platform: platform,
                playlistID: pid,
                tracks: tracks,
                credentials: account.credentials
            )
        }
    }
}

struct PlaylistAddition {
    static let notification = Notification.Name("AntunesPlaylistAddition")
    let platform: MusicPlatform
    let playlistID: String
    let accountID: String
    let tracks: [Track]

    @MainActor func publish() {
        NotificationCenter.default.post(name: Self.notification, object: self)
    }
}
