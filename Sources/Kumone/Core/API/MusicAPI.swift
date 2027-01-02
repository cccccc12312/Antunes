import Foundation

/// Typed API surface, mapped to eapi and web API endpoints.
enum MusicAPI {
    @TaskLocal static var homeClient: MusicClient?
    private static var client: MusicClient { homeClient ?? .shared }

    private static func eapi<T: Decodable>(
        _ type: T.Type, _ path: String, _ payload: [String: Any] = [:],
        requiringAuthentication binding: String? = nil
    ) async throws -> T {
        let data = try await client.eapi(path, payload, requiringAuthentication: binding)
        return try client.decoded(T.self, from: data)
    }

    struct CodeOnly: Decodable {
        let code: Int
    }

    // MARK: - Auth

    struct QRKeyResponse: Decodable {
        let code: Int
        let unikey: String
    }

    static func qrKey(using client: MusicClient = .shared) async throws -> String {
        let data = try await client.eapi("/login/qrcode/unikey", ["type": 3])
        return try client.decoded(QRKeyResponse.self, from: data).unikey
    }

    static func qrLoginURL(unikey: String) -> String? {
        Upstream.webURL("/login?codekey=\(unikey)")?.absoluteString
    }

    struct QRCheckResponse: Decodable {
        let code: Int
        let message: String?
        let nickname: String?
        let avatarUrl: String?
    }

    /// Codes: 800 expired · 801 waiting · 802 scanned · 803 success.
    /// On 803 the auth cookies arrive via Set-Cookie and are absorbed by the client.
    static func qrCheck(unikey: String, using client: MusicClient = .shared) async throws -> QRCheckResponse {
        let data = try await client.eapi("/login/qrcode/client/login", ["key": unikey, "type": 3])
        return try JSONDecoder().decode(QRCheckResponse.self, from: data)
    }

    /// Sends an SMS verification code for phone-number login
    /// (upstream: `/weapi/sms/captcha/sent`). Uses encrypted weapi with
    /// client version cookies so risk control sees a consistent session.
    static func sendSMSCode(phone: String, countryCode: String = "86", using client: MusicClient = .shared) async throws {
        let data = try await client.weapi("/sms/captcha/sent",
                                          ["ctcode": countryCode, "cellphone": phone,
                                           "secrete": "music_middleuser_pclogin"])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    /// Phone-number login with an SMS code (`/weapi/w/login/cellphone`, with
    /// iOS `eapi` fallback when the web channel hits version/risk rejection).
    static func loginCellphone(phone: String, captcha: String, countryCode: String = "86", using client: MusicClient = .shared) async throws {
        let payload: [String: Any] = [
            "type": "1",
            "https": "true",
            "phone": phone,
            "countrycode": countryCode,
            "captcha": captcha,
            "remember": "true",
            "rememberLogin": "true",
        ]
        var data = try await client.weapi("/w/login/cellphone", payload)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            let msg = (obj["message"] as? String) ?? (obj["msg"] as? String) ?? ""
            let shouldFallback = code == -460 || code == -462 || code == 8821 || code == 502
                || msg.contains("升级新版本") || msg.contains("切换其他登录方式")
            if shouldFallback {
                let iosOverrides: [String: String] = [
                    "os": "ios",
                    "appver": "9.0.90",
                    "osver": "16.2",
                    "channel": "distribution",
                ]
                if let fallbackData = try? await client.eapi("/w/login/cellphone", payload, headerOverrides: iosOverrides) {
                    data = fallbackData
                }
            }
        }
        _ = try client.decoded(CodeOnly.self, from: data)
        guard client.isLoggedIn else {
            throw MusicAPIError.business(code: -1, message: String(localized: "登录失败，请重试", bundle: AppLanguage.bundle))
        }
    }

    /// An isolated client keeps a late logout response away from a newer login.
    static func logout(
        detachedCookies: [String: String],
        using client: MusicClient = MusicClient(configuration: .ephemeral, persistsCookies: false)
    ) async throws {
        client.setCookies(detachedCookies)
        let data = try await client.eapi("/logout", absorbResponseCookies: false)
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    static func refreshLogin() async {
        _ = try? await client.eapi("/login/token/refresh")
    }

    enum CookieLoginError: LocalizedError {
        case invalidHeader
        case validationFailed

        var errorDescription: String? {
            switch self {
            case .invalidHeader: return String(localized: "请输入有效的 Cookie，包含非空的 MUSIC_U，可选 __csrf", bundle: AppLanguage.bundle)
            case .validationFailed: return String(localized: "Cookie 登录验证失败，请检查 Cookie 或稍后重试", bundle: AppLanguage.bundle)
            }
        }
    }

    struct VerifiedLogin {
        let profile: UserProfile
        let cookies: [String: String]
    }

    /// Browser Cookie headers use single semicolons, unlike QR response cookies.
    /// Candidate credentials stay in an isolated jar until the account is verified.
    static func loginWithCookie(
        _ header: String,
        using candidate: MusicClient = MusicClient(configuration: .ephemeral, persistsCookies: false)
    ) async throws -> VerifiedLogin {
        var authentication: [String: String] = [:]
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard name == "MUSIC_U" || name == "__csrf" else { continue }
            guard pair.count == 2, authentication[name] == nil else { throw CookieLoginError.invalidHeader }
            let value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.allSatisfy({
                $0 >= 0x21 && $0 <= 0x7e && $0 != 0x22 && $0 != 0x2c && $0 != 0x5c
            }) else { throw CookieLoginError.invalidHeader }
            authentication[name] = value
        }
        guard authentication["MUSIC_U"] != nil else { throw CookieLoginError.invalidHeader }
        try Task.checkCancellation()
        do {
            try candidate.replaceAuthentication(with: authentication)
            guard let profile = try await userAccount(using: candidate), profile.userId > 0 else {
                throw CookieLoginError.validationFailed
            }
            try Task.checkCancellation()
            return VerifiedLogin(profile: profile, cookies: candidate.authenticationCookies())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Server and transport errors may contain credential material.
            throw CookieLoginError.validationFailed
        }
    }

    struct AccountResponse: Decodable {
        let code: Int
        let profile: UserProfile?
    }

    static func userAccount(using client: MusicClient = .shared) async throws -> UserProfile? {
        let data = try await client.eapi("/nuser/account/get")
        return try client.decoded(AccountResponse.self, from: data).profile
    }

    // MARK: - User library

    struct UserPlaylistsResponse: Decodable {
        let playlist: [PlaylistSummary]
        let more: Bool?
    }

    static func userPlaylists(uid: Int, limit: Int = 2000, offset: Int = 0) async throws -> [PlaylistSummary] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.userPlaylists()
        }
        return try await eapi(UserPlaylistsResponse.self, "/user/playlist",
                              ["uid": uid, "limit": limit, "offset": offset, "includeVideo": true]).playlist
    }

    struct LikelistResponse: Decodable {
        let ids: [Int]
    }

    static func likedTrackIDs(uid: Int) async throws -> [Int] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.favorites().map(\.id)
        }
        return try await eapi(LikelistResponse.self, "/song/like/get", ["uid": uid]).ids
    }

    /// Through the eapi as the desktop client likes a
    /// song: the web API answers "当前环境异常，已取消喜欢" to a client its
    /// risk control does not recognize, and the heart goes back.
    static func likeTrack(id: Int, like: Bool) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.like(id: id, liked: like)
            return
        }
        _ = try await eapi(CodeOnly.self, "/radio/like",
                           ["alg": "itembased", "trackId": String(id), "like": like ? "true" : "false", "time": "3"])
    }

    struct SublistResponse<Item: Decodable>: Decodable {
        let data: [Item]
        let count: Int?
        let hasMore: Bool?
    }

    static func likedAlbums(limit: Int = 500, offset: Int = 0) async throws -> [AlbumSummary] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.likedAlbums()
        }
        return try await eapi(SublistResponse<AlbumSummary>.self, "/album/sublist",
                       ["limit": limit, "offset": offset, "total": true]).data
    }

    static func likedArtists(limit: Int = 500, offset: Int = 0) async throws -> [ArtistSummary] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.likedArtists()
        }
        return try await eapi(SublistResponse<ArtistSummary>.self, "/artist/sublist",
                       ["limit": limit, "offset": offset, "total": true]).data
    }

    struct PlayRecordResponse: Decodable {
        let weekData: [PlayRecordItem]?
        let allData: [PlayRecordItem]?
    }

    static func playRecords(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.playRecords(week: week)
        }
        let resp = try await eapi(PlayRecordResponse.self, "/v1/play/record",
                                  ["uid": uid, "type": week ? 1 : 0])
        return (week ? resp.weekData : resp.allData) ?? []
    }

    struct RecentSongsResponse: Decodable {
        struct Body: Decodable {
            let list: [RecentPlay]

            private enum CodingKeys: String, CodingKey {
                case list
            }

            /// Skips an entry that is not a song rather than losing the list.
            private struct Entry: Decodable {
                let play: RecentPlay?
                init(from decoder: Decoder) throws { play = try? RecentPlay(from: decoder) }
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                list = ((try? c.decode([Entry].self, forKey: .list)) ?? []).compactMap(\.play)
            }
        }

        let data: Body?
    }

    /// The official 最近播放 list: songs in the order they were last played,
    /// on any device of the account. `/v1/play/record` (`playRecords`) is the
    /// listening ranking instead, ordered by play count (#198).
    static func recentSongs(limit: Int = 300, using client: MusicClient = .shared) async throws -> [RecentPlay] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.recentSongs(limit: limit)
        }
        let data = try await client.eapi("/play-record/song/list", ["limit": limit])
        let resp = try client.decoded(RecentSongsResponse.self, from: data)
        var seen: Set<Int> = []
        return (resp.data?.list ?? []).filter { $0.song.id > 0 && seen.insert($0.song.id).inserted }
    }

    struct CloudResponse: Decodable {
        let data: [CloudSongItem]?
        let hasMore: Bool?
        /// Bytes; served as a number or a numeric string depending on account age.
        let size: Int64?
        let maxSize: Int64?

        private enum CodingKeys: String, CodingKey {
            case data, hasMore, size, maxSize
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            data = try? c.decode([CloudSongItem].self, forKey: .data)
            hasMore = try? c.decode(Bool.self, forKey: .hasMore)
            size = (try? c.decode(Int64.self, forKey: .size))
                ?? (try? c.decode(String.self, forKey: .size)).flatMap(Int64.init)
            maxSize = (try? c.decode(Int64.self, forKey: .maxSize))
                ?? (try? c.decode(String.self, forKey: .maxSize)).flatMap(Int64.init)
        }
    }

    static func cloudSongs(limit: Int = 1000, offset: Int = 0) async throws -> CloudResponse {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.cloudSongs()
        }
        return try await eapi(CloudResponse.self, "/v1/cloud/get", ["limit": limit, "offset": offset])
    }

    static func cloudDelete(id: Int) async throws {
        _ = try await eapi(CodeOnly.self, "/cloud/del", ["songIds": "[\(id)]"])
    }

    /// `startplay` weblog — writes the song into the 最近播放 (recent-plays)
    /// list. The service needs this *and* the `play` weblog; sending only `play`
    /// (as before) bumped the listening ranking but never wrote 最近播放 (#33).
    static func scrobbleStart(trackID: Int, sourceID: Int) async {
        await sendWeblog([[
            "action": "startplay",
            "json": [
                "id": trackID, "type": "song",
                "mainsite": "1", "mainsiteWeb": "1",
                "content": "id=\(sourceID)",
            ],
        ]])
    }

    /// `play` weblog — increments the listening-ranking play count and time.
    static func scrobbleFinish(trackID: Int, sourceID: Int, seconds: Int) async {
        await sendWeblog([[
            "action": "play",
            "json": [
                "download": 0, "end": "playend", "id": trackID,
                "sourceId": String(sourceID), "time": seconds,
                "type": "song", "wifi": 0, "source": "list",
                "mainsite": "1", "mainsiteWeb": "1",
                "content": "id=\(sourceID)",
            ],
        ]])
    }

    /// Routed via eapi with the desktop-client cookie (`os=osx`) to match the
    /// reference scrobble implementation.
    private static func sendWeblog(_ log: [[String: Any]]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: log),
              let logs = String(data: data, encoding: .utf8) else { return }
        _ = try? await client.eapi("/feedback/weblog", ["logs": logs],
                                   cookieOverrides: ["os": "osx"])
    }

    // MARK: - Playlists

    struct PersonalizedResponse: Decodable {
        let result: [PlaylistSummary]
    }

    /// `provider: .netease` 表示「这条请求一定要走网易云，即使当前激活的是其它平台」——
    /// 多平台推荐页里的网易云板块用得到（那时 ExtraPlatformRouter 会把请求全导到别的平台）。
    static func personalizedPlaylists(limit: Int = 30, provider: MusicPlatform? = nil,
                                      using override: MusicClient? = nil) async throws -> [PlaylistSummary] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.recommendedPlaylists(limit: limit)
        }
        let active = override ?? client
        let data = try await active.eapi("/personalized/playlist",
                                         ["limit": limit, "total": true, "n": 1000])
        return try active.decoded(PersonalizedResponse.self, from: data).result
    }

    struct RecommendResourceResponse: Decodable {
        let recommend: [PlaylistSummary]
    }

    /// Logged-in daily recommended playlists.
    static func recommendResource() async throws -> [PlaylistSummary] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.recommendedPlaylists()
        }
        return try await eapi(RecommendResourceResponse.self, "/v1/discovery/recommend/resource").recommend
    }

    // MARK: - Homepage recommendation blocks

    /// `/homepage/block/page`：网易云首页「推荐」的板块。标题、顺序、内容全部由服务端下发，
    /// 所以板块列表跟着账号走（登录后才会出现「根据…为你推荐」这类个性化板块）。
    struct HomePageResponse: Decodable {
        let data: Payload?

        struct Payload: Decodable {
            let blocks: [Block]?
        }

        struct Block: Decodable {
            let blockCode: String?
            let uiElement: UIElement?
            let creatives: [Creative]?

            /// 板块标题：服务端有时给 subTitle，有时只给 mainTitle。
            var title: String? {
                [uiElement?.subTitle?.title, uiElement?.mainTitle?.title]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
            }

            /// 同一板块内按「类型+id」去重：服务端会在多个 creative 里重复同一张歌单。
            var resources: [Creative.Resource] {
                var seen = Set<String>()
                return (creatives ?? []).flatMap { $0.resources ?? [] }
                    .filter { seen.insert($0.dedupeKey).inserted }
            }
        }

        struct UIElement: Decodable {
            struct Title: Decodable { let title: String? }
            struct Image: Decodable { let imageUrl: String? }

            let mainTitle: Title?
            let subTitle: Title?
            let image: Image?
        }

        struct Creative: Decodable {
            let resources: [Resource]?

            struct Resource: Decodable {
                let resourceType: String?
                let resourceId: IdText?
                let uiElement: UIElement?
                let resourceExtInfo: Ext?

                struct Ext: Decodable {
                    let playCount: Int?
                    let song: Track?
                }

                /// 服务端的 resourceId 有时是字符串、有时是数字。
                struct IdText: Decodable {
                    let text: String

                    init(from decoder: Decoder) throws {
                        let container = try decoder.singleValueContainer()
                        if let string = try? container.decode(String.self) {
                            text = string
                        } else if let number = try? container.decode(Int64.self) {
                            text = String(number)
                        } else {
                            text = ""
                        }
                    }
                }

                var id: Int { Int(resourceId?.text ?? "") ?? 0 }
                var dedupeKey: String { "\(resourceType ?? "")|\(resourceId?.text ?? "")" }
                var song: Track? { resourceExtInfo?.song }
                var title: String? { uiElement?.mainTitle?.title }
                var subtitle: String? { uiElement?.subTitle?.title }
                var coverURL: String? { uiElement?.image?.imageUrl }
            }
        }
    }

    static func homepageBlocks() async throws -> [HomePageResponse.Block] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        let response = try await eapi(HomePageResponse.self, "/homepage/block/page",
                                      ["refresh": false, "cursor": ""])
        return response.data?.blocks ?? []
    }

    struct RecommendSongsResponse: Decodable {
        struct Body: Decodable {
            let dailySongs: [Track]?
        }

        // New accounts with no listening history get `"data": null`.
        let data: Body?
    }

    static func dailyRecommendSongs(provider: MusicPlatform? = nil,
                                    using override: MusicClient? = nil) async throws -> [Track] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.recommendations(fm: false)
        }
        // 传入 client 时用它取数：多平台推荐页里的网易云板块、以及激活了别的平台时的
        // 「保存的网易云账号」，都要靠这个 client 带着 cookie 才能拿到每日推荐。
        let active = override ?? client
        let data = try await active.eapi("/v3/discovery/recommend/songs")
        return try active.decoded(RecommendSongsResponse.self, from: data).data?.dailySongs ?? []
    }

    struct RecommendDislikeResponse: Decodable {
        let data: Track

        private enum CodingKeys: String, CodingKey {
            case data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let track = try container.decode(Track.self, forKey: .data)
            guard track.id > 0,
                  !track.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .data,
                    in: container,
                    debugDescription: "Recommendation replacement is incomplete"
                )
            }
            data = track
        }
    }

    static func dislikeRecommendedSong(id: Int) async throws -> Track {
        try await eapi(
            RecommendDislikeResponse.self,
            "/v2/discovery/recommend/dislike",
            ["resId": id, "resType": 4, "sceneType": 1]
        ).data
    }

    static func addToMusicBlacklist(_ target: MusicBlacklistTarget,
                                    using client: MusicClient = .shared) async throws {
        guard client.isLoggedIn else { throw MusicAPIError.needLogin }
        let type: String
        let id: Int
        switch target {
        case .song(let songID):
            type = "song"
            id = songID
        case .artist(let artistID):
            type = "artist"
            id = artistID
        }
        guard id > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这项音乐内容", bundle: AppLanguage.bundle))
        }
        let data = try await client.eapi("/music-blacklist/add",
                                         ["contentType": type, "contentIdList": [String(id)]])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    // MARK: - Comments

    /// The comment thread of a song.
    static func songCommentThread(songID: Int) -> String { "R_SO_4_\(songID)" }

    /// A page of a song's latest comments from `offset`, and on the first
    /// page its hot comments too.
    static func songComments(songID: Int, limit: Int = 20, offset: Int = 0,
                             using client: MusicClient = .shared) async throws -> SongCommentsPage {
        if await ExtraPlatformRouter.shared.hasSong(songID) {
            return try await ExtraPlatformRouter.shared.songComments(songID: songID, limit: limit, offset: offset)
        }
        return try await neteaseSongComments(songID: songID, limit: limit, offset: offset, using: client)
    }

    static func neteaseSongComments(songID: Int, limit: Int = 20, offset: Int = 0,
                                    using client: MusicClient = .shared) async throws -> SongCommentsPage {
        guard songID > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这首歌曲", bundle: AppLanguage.bundle))
        }
        let data = try await client.eapi("/v1/resource/comments/\(songCommentThread(songID: songID))",
                                         ["limit": limit, "offset": offset])
        return try client.decoded(SongCommentsPage.self, from: data)
    }

    static func neteaseHotComments(songID: Int, limit: Int = 20, offset: Int = 0,
                                   using client: MusicClient = .shared) async throws -> SongCommentsPage {
        guard songID > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这首歌曲", bundle: AppLanguage.bundle))
        }
        let data = try await client.eapi("/v1/resource/hotcomments/\(songCommentThread(songID: songID))",
                                         ["limit": limit, "offset": offset])
        let page = try client.decoded(SongCommentsPage.self, from: data)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let hasMore = json["hasMore"] as? Bool {
            return SongCommentsPage(hot: page.hot, latest: [], total: page.total, more: hasMore)
        }
        return SongCommentsPage(hot: page.hot, latest: [], total: page.total, more: page.more || page.hot.count >= limit)
    }

    /// Likes a comment for the signed-in listener, or takes the like back.
    static func likeComment(threadID: String, commentID: Int, like: Bool,
                            using client: MusicClient = .shared) async throws {
        guard client.isLoggedIn else { throw MusicAPIError.needLogin }
        guard commentID > 0 else {
            throw MusicAPIError.business(code: 400, message: String(localized: "无法识别这条评论", bundle: AppLanguage.bundle))
        }
        let data = try await client.eapi(like ? "/v1/comment/like" : "/v1/comment/unlike",
                                         ["threadId": threadID, "commentId": String(commentID)])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    struct PlaylistDetailResponse: Decodable {
        let playlist: PlaylistDetail
        let privileges: [TrackPrivilege]?
    }

    static func playlistDetail(id: Int, sourcePlatform: MusicPlatform? = nil) async throws -> PlaylistDetailResponse {
        guard sourcePlatform != .qq else { throw MusicProviderError.unsupported }
        if let sourcePlatform, sourcePlatform.isExtraPlatform {
            return try await ProviderPlatformOverride.runHome(as: sourcePlatform) {
                try await ExtraPlatformRouter.shared.playlistDetail(id: id, sourcePlatform: sourcePlatform)
            }
        }
        if sourcePlatform == nil, await ExtraPlatformRouter.shared.hasPlaylist(id) {
            return try await ExtraPlatformRouter.shared.playlistDetail(id: id)
        }
        let payload = ["id": id, "n": 100_000, "s": 8]
        if sourcePlatform == .netease {
            return try await withNeteaseRecommendationSession {
                try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail", payload)
            }
        }
        return try await eapi(PlaylistDetailResponse.self, "/v6/playlist/detail", payload)
    }

    @MainActor static func withNeteaseRecommendationSession<T>(_ operation: () async throws -> T) async throws -> T {
        let session = SavedNeteaseSession.shared
        let preferred = session.client() ?? (AccountStore.shared.hasAuthCookie ? MusicClient.shared : session.guestClient)
        do {
            return try await $homeClient.withValue(preferred, operation: operation)
        } catch {
            try Task.checkCancellation()
            guard preferred !== session.guestClient else { throw error }
            // Retry only this read as a guest; non-public lists still need the server's permission.
            return try await $homeClient.withValue(session.guestClient, operation: operation)
        }
    }

    struct PlaylistBrief: Decodable {
        struct Body: Decodable {
            let id: Int
            let name: String?
            let coverImgUrl: String?
        }

        let playlist: Body
    }

    /// Lightweight name + cover fetch (used for the personalized radar playlists,
    /// whose title/artwork are generated per account).
    static func playlistBrief(id: Int) async throws -> PlaylistBrief.Body {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            throw MusicProviderError.unsupported
        }
        return try await eapi(PlaylistBrief.self, "/v6/playlist/detail", ["id": id, "n": 1, "s": 0]).playlist
    }

    struct SongDetailResponse: Decodable {
        let songs: [Track]
        let privileges: [TrackPrivilege]?
    }

    /// Through the eapi, as the desktop client reads song details: the web
    /// API's privileges call some VIP songs taken down (`st` -100) for
    /// subscribers, whom the eapi streams them to.
    static func songDetails(ids: [Int], sourcePlatform: MusicPlatform? = nil) async throws -> SongDetailResponse {
        guard !ids.isEmpty else { return SongDetailResponse(songs: [], privileges: []) }
        if sourcePlatform?.isExtraPlatform == true {
            return SongDetailResponse(songs: [], privileges: [])
        }
        if sourcePlatform == nil, await ExtraPlatformRouter.shared.activePlatform != nil {
            return SongDetailResponse(songs: [], privileges: [])
        }
        let c = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        if sourcePlatform == .netease {
            return try await withNeteaseRecommendationSession {
                try await eapi(SongDetailResponse.self, "/v3/song/detail", ["c": c])
            }
        }
        return try await eapi(SongDetailResponse.self, "/v3/song/detail", ["c": c])
    }

    struct TopPlaylistResponse: Decodable {
        let playlists: [PlaylistSummary]
        let total: Int?
        let more: Bool?
    }

    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0, provider: MusicPlatform? = nil) async throws -> TopPlaylistResponse {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            let lists = offset == 0 ? try await ExtraPlatformRouter.shared.recommendedPlaylists(limit: limit) : []
            return TopPlaylistResponse(playlists: lists, total: lists.count, more: false)
        }
        return try await eapi(TopPlaylistResponse.self, "/playlist/list",
                       ["cat": category, "order": order, "limit": limit, "offset": offset, "total": true])
    }

    struct HighQualityResponse: Decodable {
        let playlists: [PlaylistSummary]
        let lasttime: Int?
        let more: Bool?
    }

    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0, provider: MusicPlatform? = nil) async throws -> HighQualityResponse {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            let lists = before == 0 ? try await ExtraPlatformRouter.shared.recommendedPlaylists(limit: limit) : []
            return HighQualityResponse(playlists: lists, lasttime: nil, more: false)
        }
        return try await eapi(HighQualityResponse.self, "/playlist/highquality/list",
                       ["cat": category, "limit": limit, "lasttime": before, "total": true])
    }

    struct ToplistResponse: Decodable {
        let list: [ToplistItem]
    }

    nonisolated(unsafe) static var knownToplistIDs: Set<Int> = [19_723_756, 3_779_629, 2_884_035, 3_778_678, 60198]

    static func toplists(provider: MusicPlatform? = nil) async throws -> [ToplistItem] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            let list = try await ExtraPlatformRouter.shared.topLists()
            for item in list { knownToplistIDs.insert(item.id) }
            return list
        }
        let list = try await eapi(ToplistResponse.self, "/toplist").list
        for item in list { knownToplistIDs.insert(item.id) }
        return list
    }

    struct PlaylistCreateResponse: Decodable {
        let code: Int
        let id: Int?
    }

    @discardableResult
    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        if await MainActor.run(body: { QQMusicAuth.shared.isActivePlatform }) {
            let created = try await QQMusicAuth.shared.createPlaylist(name: name)
            return Int(created.id) ?? created.dirid
        }
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.createPlaylist(name: name, isPrivate: isPrivate)
        }
        return try await eapi(PlaylistCreateResponse.self, "/playlist/create",
                       ["name": name, "privacy": isPrivate ? 10 : 0, "type": "NORMAL"]).id
    }

    @discardableResult
    static func renamePlaylist(id: Int, name: String, binding: String? = nil) async throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MusicAPIError.business(code: 400, message: "歌单名称不能为空") }
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.renamePlaylist(id: id, name: trimmed)
        }
        _ = try await eapi(CodeOnly.self, "/playlist/name/update", ["id": id, "name": trimmed],
                           requiringAuthentication: binding)
        return trimmed
    }

    static func updatePlaylistDescription(id: Int, description: String, binding: String) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            throw MusicProviderError.unsupported
        }
        guard id > 0, description.utf16.count <= 1000 else { throw MusicAPIError.decoding("Invalid playlist description") }
        _ = try await eapi(CodeOnly.self, "/playlist/desc/update", ["id": id, "desc": description],
                           requiringAuthentication: binding)
    }

    private struct PlaylistUploadSlot: Decodable {
        struct Body: Decodable {
            let objectKey: String
            let token: String
            let docId: String
            let numericDocId: UInt64?

            private enum CodingKeys: String, CodingKey { case objectKey, token, docId }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                objectKey = try c.decode(String.self, forKey: .objectKey)
                token = try c.decode(String.self, forKey: .token)
                if let text = try? c.decode(String.self, forKey: .docId) {
                    docId = text
                    numericDocId = nil
                } else {
                    let value = try c.decode(UInt64.self, forKey: .docId)
                    docId = String(value)
                    numericDocId = value
                }
            }
        }
        let result: Body
    }

    private struct PlaylistCoverResponse: Decodable {
        let code: Int
        let url: String?
    }

    private enum CoverSaveError: LocalizedError {
        case credentials, upload, commit
        var errorDescription: String? {
            switch self {
            case .credentials: String(localized: "获取封面上传凭证失败，请重试", bundle: AppLanguage.bundle)
            case .upload: String(localized: "图片上传失败，请重试", bundle: AppLanguage.bundle)
            case .commit: String(localized: "更新歌单封面失败，请重试", bundle: AppLanguage.bundle)
            }
        }
    }

    static func updatePlaylistCover(id: Int, jpeg: Data, binding: String) async throws -> String {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            throw MusicProviderError.unsupported
        }
        guard id > 0, !jpeg.isEmpty, jpeg.count <= 768 * 1024 else { throw MusicAPIError.decoding("Invalid playlist cover") }
        let slotPayload: [String: Any] = [
            "bucket": "yyimgs", "ext": "jpg", "filename": "playlist.jpg", "local": false,
            "nos_product": 0, "type": "other", "return_body": #"{"code":200,"size":"$(ObjectSize)"}"#
        ]
        let slot: PlaylistUploadSlot.Body
        do {
            // eapi 优先（App 通道签发的 token 与 eapi 登录态同源），weapi 兜底。
            // eapi / weapi 都可能下发 token；只认纯 ASCII（中间允许一个空格）、id 合法的那个。
            func usable(_ value: PlaylistUploadSlot?) -> Bool {
                guard let body = value?.result else { return false }
                let trimmed = body.token.trimmingCharacters(in: .whitespacesAndNewlines)
                return !trimmed.isEmpty
                    && trimmed.range(of: "^[!-~](?:[ -~]{0,4094}[!-~])?$", options: .regularExpression) != nil
                    && body.docId.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil
            }
            var allocated: PlaylistUploadSlot?
            do {
                let data = try await client.eapi("/nos/token/alloc", slotPayload)
                allocated = try? client.decoded(PlaylistUploadSlot.self, from: data)
            } catch is CancellationError { throw CancellationError() }
            catch { allocated = nil }
            if !usable(allocated) {
                let data = try await client.playlistCoverWebRequest("/nos/token/alloc", slotPayload, binding: binding)
                allocated = try client.decoded(PlaylistUploadSlot.self, from: data)
            }
            guard usable(allocated), let value = allocated else { throw CoverSaveError.credentials }
            slot = value.result
        } catch is CancellationError { throw CancellationError() }
        catch { throw CoverSaveError.credentials }
        guard let path = MusicClient.playlistCoverPath(slot.objectKey),
              slot.docId.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil else {
            throw CoverSaveError.credentials
        }
        do {
            try await client.uploadPlaylistCoverJPEG(jpeg, path: path, token: slot.token, binding: binding)
        } catch is CancellationError { throw CancellationError() }
        catch { throw CoverSaveError.upload }
        let result: PlaylistCoverResponse
        do {
            let coverIdentifier: Any = slot.numericDocId.map { NSNumber(value: $0) as Any } ?? slot.docId
            let data = try await client.playlistCoverWebRequest("/playlist/cover/update",
                                                                 ["id": id, "coverImgId": coverIdentifier], binding: binding)
            result = try client.decoded(PlaylistCoverResponse.self, from: data)
        } catch is CancellationError { throw CancellationError() }
        catch { throw CoverSaveError.commit }
        if let url = result.url, var parts = URLComponents(string: url),
           let host = parts.host, host.hasSuffix(".music.126.net"), parts.user == nil,
           parts.password == nil, parts.port == nil, ["http", "https"].contains(parts.scheme ?? "") {
            parts.scheme = "https"
            if let url = parts.url { return url.absoluteString }
        }
        return "https://p1.music.126.net/" + path
    }

    static func deletePlaylist(id: Int, binding: String? = nil) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.deletePlaylist(id: id)
            return
        }
        _ = try await eapi(CodeOnly.self, "/playlist/remove", ["ids": "[\(id)]"], requiringAuthentication: binding)
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.subscribePlaylist(id: id, subscribe: subscribe)
            return
        }
        _ = try await eapi(CodeOnly.self, "/playlist/\(subscribe ? "subscribe" : "unsubscribe")", ["id": id])
    }

    struct ManipulateResponse: Decodable {
        let code: Int?
    }

    static func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        if await MainActor.run(body: { QQMusicAuth.shared.isActivePlatform }) {
            try await QQMusicAuth.shared.updatePlaylistTracks(playlistID: playlistID, songIDs: trackIDs, adding: op == "add")
            return
        }
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.playlistTracks(op: op, playlistID: playlistID, trackIDs: trackIDs)
            return
        }
        let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
        let data = try await client.eapi("/playlist/manipulate/tracks",
                                         ["op": op, "pid": playlistID, "trackIds": ids, "imme": "true"])
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            // 512: already-in-playlist quirk — retry with doubled ids like the reference impl
            if code == 512, op == "add" {
                let doubled = "[" + (trackIDs + trackIDs).map(String.init).joined(separator: ",") + "]"
                _ = try await client.eapi("/playlist/manipulate/tracks",
                                          ["op": op, "pid": playlistID, "trackIds": doubled, "imme": "true"])
                return
            }
            throw MusicAPIError.business(code: code, message: obj["message"] as? String)
        }
    }

    /// 同步自建歌单内歌曲顺序到官方服务器（网易云 `/playlist/manipulate/tracks` `op=update`）。
    static func reorderPlaylistTracks(playlistID: Int, trackIDs: [Int]) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            throw MusicAPIError.business(code: -1, message: "当前平台暂不支持同步歌单排序")
        }
        let ids = "[" + trackIDs.map(String.init).joined(separator: ",") + "]"
        let data = try await client.eapi("/playlist/manipulate/tracks",
                                         ["op": "update", "pid": playlistID, "trackIds": ids, "imme": "true"])
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            throw MusicAPIError.business(code: code, message: obj["message"] as? String ?? "歌单排序同步失败")
        }
    }

    struct IntelligenceResponse: Decodable {
        struct Item: Decodable {
            let songInfo: Track?
            let id: Int?
        }

        let data: [Item]?
    }

    /// 心动模式 — generates a heartbeat-mode queue from a seed song in a playlist.
    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        let resp = try await eapi(IntelligenceResponse.self, "/playmode/intelligence/list",
                                  ["songId": songID, "type": "fromPlayOne",
                                   "playlistId": playlistID, "startMusicId": songID, "count": 1])
        return (resp.data ?? []).compactMap(\.songInfo)
    }

    // MARK: - Tracks

    struct SongURLResponse: Decodable {
        let data: [SongURLData]
    }

    static func songURL(ids: [Int], level: String, using client: MusicClient = .shared,
                        useActivePlatform: Bool = true) async throws -> [SongURLData] {
        if useActivePlatform, let first = ids.first, await ExtraPlatformRouter.shared.hasSong(first) {
            return try await ExtraPlatformRouter.shared.songURLs(ids: ids, level: level)
        }
        let idString = "[" + ids.map(String.init).joined(separator: ",") + "]"
        var payload: [String: Any] = ["ids": idString, "level": level, "encodeType": "flac"]
        if level == "sky" { payload["immerseType"] = "c51" }
        let data = try await client.eapi("/song/enhance/player/url/v1", payload)
        return try client.decoded(SongURLResponse.self, from: data).data
    }

    /// `songURL`, asked once more after a moment when the request dies in
    /// transit. The first request after the app sat idle often lands on a
    /// pooled connection the server already closed; URLSession retries a GET
    /// on its own but not this POST, so the first song played failed with
    /// 无法播放 while a second try a moment later worked (#210). Reading a
    /// playback URL changes nothing, so asking twice is safe.
    static func songURLRetrying(ids: [Int], level: String, using client: MusicClient = .shared,
                                useActivePlatform: Bool = true,
                                retryDelay: Duration = .milliseconds(400)) async throws -> [SongURLData] {
        do {
            return try await songURL(ids: ids, level: level, using: client, useActivePlatform: useActivePlatform)
        } catch where TransientRequestFailure.matches(error) {
            try await Task.sleep(for: retryDelay)
            return try await songURL(ids: ids, level: level, using: client, useActivePlatform: useActivePlatform)
        }
    }

    /// Download eligibility is resolved independently of the playback URL.
    /// An injectable client lets the compatibility probe use an isolated cookie
    /// jar without reading or changing the listener's current login.
    static func songDownloadResource(track: Track, level: String, accountScope: String,
                                     client: MusicClient = .shared, mode: PlaybackSources.Mode? = nil,
                                     allowsMetered: Bool = true) async throws -> OfflineAudioResource {
        #if os(iOS)
        let selectedMode = await MainActor.run { mode ?? PlaybackSources.shared.mode }
        // 播放档位与下载档位同一档：直接用正在播的那条流，和播放拿到同一份字节。
        if let shared = await playbackSharedDownloadResource(track: track, level: level, accountScope: accountScope) {
            return shared
        }
        switch selectedMode {
        case .custom:
            let tier = AudioQuality(rawValue: level) ?? .exhigh
            // 始终走自定义音源前景下载（ephemeral URLSession + 完整校验 + 落盘 file://），
            // 避免后台 nsurlsessiond 报 NSURLErrorDomain -3000 及 Content-Length 缺失导致 byteCount==0 不可下载。
            if let file = try await CustomSourceResolver.sharedAudio(track: track, quality: tier, accountScope: accountScope,
                                                                     createIfMissing: true, allowsMetered: allowsMetered) {
                return OfflineAudioResource(descriptor: file.descriptor, url: file.url, sharedCustomFile: file)
            }
            try Task.checkCancellation()
            throw OfflineAudioError.unavailable
        case .accounts:
            return try await PlayerService.shared.downloadFromMember(track: track, level: level, accountScope: accountScope)
        case .pathPriority, .qualityPriority:
            do {
                return try await officialDownloadResource(track: track, level: level, accountScope: accountScope, client: client)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let tier = AudioQuality(rawValue: level) ?? .exhigh
                if let file = try? await CustomSourceResolver.sharedAudio(track: track, quality: tier, accountScope: accountScope,
                                                                          createIfMissing: true, allowsMetered: allowsMetered) {
                    return OfflineAudioResource(descriptor: file.descriptor, url: file.url, sharedCustomFile: file)
                }
                throw error
            }
        case .official:
            return try await officialDownloadResource(track: track, level: level, accountScope: accountScope, client: client)
        }
        #else
        do {
            return try await officialDownloadResource(track: track, level: level, accountScope: accountScope, client: client)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // 官方链路拿不到直链（灰歌、脚本专属源）时开放自定义音源：
            // 脚本给出的直链一样能离线，落盘仍归当前账号目录。
            guard let custom = await customSourceDownloadResource(track: track, level: level, accountScope: accountScope) else { throw error }
            return custom
        }
        #endif
    }

    private static func officialDownloadResource(track: Track, level: String, accountScope: String,
                                                 client: MusicClient) async throws -> OfflineAudioResource {
        let isQQ = await MainActor.run {
            track.platformSong?.source == .qq || QQMusicAuth.shared.trackMeta(for: track.id) != nil
        }
        if isQQ {
            return try await QQMusicAuth.shared.downloadResource(track: track, level: level, accountScope: accountScope)
        }
        let routedToExtra = await ExtraPlatformRouter.shared.hasSong(track.id)
        if track.platformSong != nil || routedToExtra {
            let source = track.platformSong?.source.platform
            let requested = AudioQuality(rawValue: level) ?? .exhigh
            let tier = source.map { requested.atMost(in: AudioQuality.choices(for: $0)).rawValue } ?? level
            return try await ExtraPlatformRouter.shared.downloadResource(track: track, level: tier, accountScope: accountScope)
        }
        // 下载也要像播放那样逐档回落：会员到期或该曲没有更高音源时，
        // 服务端对请求档位回空 url，直接失败会让「无损」用户一夜之间什么都下不了。
        // 顺序：请求档位 → 依次降低 → 标准。任一档拿到完整音源即用该档记录。
        var lastError: Error = OfflineAudioError.unavailable
        // 下载接口有时不报错，而是直接回一条低档的直链（要母带给无损），
        // 所以这里按「回报档位」验收：低于本轮请求档位的不算成功，先留着当兜底，
        // 继续往上问播放接口要同一档的直链。
        var lowerFallback: OfflineAudioResource?
        for candidate in downloadFallbackLevels(from: level) {
            let requestedRank = (AudioQuality(rawValue: candidate) ?? .exhigh).qualityRank
            if let data = try? await songDownloadURL(id: track.id, level: candidate, client: client),
               let resource = try? downloadResource(data: data, track: track, accountScope: accountScope,
                                                    requestedQuality: candidate) {
                let servedRank = (AudioQuality(rawValue: resource.descriptor.identity.quality) ?? .exhigh).qualityRank
                if servedRank >= requestedRank { return resource }
                if lowerFallback == nil { lowerFallback = resource }
            } else {
                lastError = OfflineAudioError.unavailable
            }
            // 下载接口这一档给不了、或偷偷降到别的档：问播放接口要这一档的直链，
            // 播放能拿到母带，下载就跟着拿母带。
            if let player = await playerURLDownloadResource(track: track, level: candidate,
                                                             accountScope: accountScope, client: client) {
                let servedRank = (AudioQuality(rawValue: player.descriptor.identity.quality) ?? .exhigh).qualityRank
                if servedRank >= requestedRank { return player }
                if lowerFallback == nil { lowerFallback = player }
            }
        }
        if let lowerFallback { return lowerFallback }
        throw lastError
    }

    /// 用已启用的 LX 脚本解析一条可下载直链；identity 里带 accountScope，
    /// 文件因此落在 `OfflineStore` 的当前账号目录下，切号后互不可见。
    private static func customSourceDownloadResource(track: Track, level: String, accountScope: String) async -> OfflineAudioResource? {
        guard !track.isCloud, track.platformSong?.kugouCloud == nil, track.duration > 0,
              let result = await CustomSourceResolver.bestAvailable(track: track, upTo: AudioQuality(rawValue: level) ?? .exhigh), !Task.isCancelled else { return nil }
        let identity = OfflineAudioIdentity(
            accountScope: accountScope, trackID: track.id, source: Upstream.tag,
            quality: result.quality.rawValue, format: result.format,
            contentMD5: Data("custom:\(result.sourceID):\(result.platform):\(track.id):\(result.token):\(result.quality.rawValue):\(result.byteCount)".utf8).md5Hex()
        )
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: result.byteCount, duration: track.duration,
                                                preservesDeclaredQuality: true)
        do { try descriptor.validate() } catch { return nil }
        return OfflineAudioResource(descriptor: descriptor, url: result.stream.url)
    }

    /// 用「播放接口」的直链做下载源。播放能拿到、下载接口拿不到的档位（网易云母带）
    /// 靠这条兜住：字节从同一条 CDN 拉，档位按播放接口回报的实际档位记录。
    private static func playerURLDownloadResource(track: Track, level: String,
                                                 accountScope: String, client: MusicClient) async -> OfflineAudioResource? {
        guard track.duration > 0,
              let data = (try? await songURLRetrying(ids: [track.id], level: level, using: client, useActivePlatform: false))?.first,
              data.id == track.id, data.code == 200, data.freeTrialInfo == nil,
              let raw = data.url, let url = URL(string: raw), !url.isFileURL else { return nil }
        let quality = data.level.flatMap(AudioQuality.init(rawValue:))?.rawValue
            ?? data.servedQualityLevel(forRequested: "lossless")
        // 优先使用接口返回的完整文件大小，部分母带 CDN 不接受 HEAD。
        let expected: Int64? = data.size > 4096 ? Int64(data.size) : await remoteByteCount(of: url)
        guard let format = data.type.flatMap({ OfflineAudioFormat(rawValue: $0.lowercased()) })
                ?? OfflineAudioFormat(rawValue: url.pathExtension.lowercased()),
              let byteCount = expected,
              byteCount > 4_096, byteCount <= 2_000_000_000 else { return nil }
        let identity = OfflineAudioIdentity(
            accountScope: accountScope, trackID: track.id, source: playbackSourceTag,
            quality: quality, format: format,
            contentMD5: Data("player:\(track.id):\(quality):\(byteCount):\(url.path)".utf8).md5Hex()
        )
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: byteCount, duration: track.duration)
        do { try descriptor.validate() } catch { return nil }
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    /// 复用播放直链时 identity 的 source 标记（下载失败要据此丢弃快照、回退重新解析）。
    static let playbackSourceTag = "playback"

    /// 播放档与下载档为同一档位时，把正在播的那条流直接当下载源。
    /// 播放接口与下载接口对同一档位的授权不同（网易云母带能播、下载只给无损），
    /// 复用它才能做到「播什么下什么」。拿不到总字节数（分块传输、只给片段）就返回 nil，
    /// 下载回落到平台下载接口。记录里的档位写实际播到的那一档，不虚标。
    static func playbackSharedDownloadResource(track: Track, level: String, accountScope: String) async -> OfflineAudioResource? {
        guard !track.isCloud, track.platformSong?.kugouCloud == nil, track.duration > 0 else { return nil }
        guard let stream = await MainActor.run(body: { PlayerService.shared.playbackStream(for: track.id) }),
              let playedRaw = stream.quality, let played = AudioQuality(rawValue: playedRaw),
              let requested = AudioQuality(rawValue: level),
              played.qualityRank == requested.qualityRank else { return nil }
        if let localURL = stream.localFileURL ?? (stream.url.isFileURL ? stream.url : nil),
           let size = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
           size > 4_096, size <= 2_000_000_000,
           let format = stream.format ?? OfflineAudioFormat(rawValue: localURL.pathExtension.lowercased()) {
            let identity = OfflineAudioIdentity(
                accountScope: accountScope, trackID: track.id, source: playbackSourceTag,
                quality: playedRaw, format: format,
                contentMD5: Data("playback-local:\(track.id):\(playedRaw):\(size):\(localURL.lastPathComponent)".utf8).md5Hex()
            )
            let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: size, duration: track.duration,
                                                    preservesDeclaredQuality: stream.isCustomSource ? true : nil)
            if (try? descriptor.validate()) != nil {
                return OfflineAudioResource(descriptor: descriptor, url: localURL)
            }
        }
        guard !stream.url.isFileURL,
              let format = stream.format ?? OfflineAudioFormat(rawValue: stream.url.pathExtension.lowercased()),
              let byteCount = await remoteByteCount(of: stream.url, headers: stream.headers),
              byteCount > 4_096, byteCount <= 2_000_000_000 else { return nil }
        let identity = OfflineAudioIdentity(
            accountScope: accountScope, trackID: track.id, source: playbackSourceTag,
            quality: playedRaw, format: format,
            contentMD5: Data("playback:\(track.id):\(playedRaw):\(byteCount):\(stream.url.path)".utf8).md5Hex()
        )
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: byteCount, duration: track.duration,
                                                preservesDeclaredQuality: stream.isCustomSource ? true : nil)
        do { try descriptor.validate() } catch { return nil }
        return OfflineAudioResource(descriptor: descriptor, url: stream.url, headers: stream.headers)
    }

    /// 只取响应头里的总字节数，不读正文（大文件不能整包拉）。
    private static func remoteByteCount(of url: URL, headers: [String: String] = [:]) async -> Int64? {
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 15
        for (k, v) in headers { head.setValue(v, forHTTPHeaderField: k) }
        if let (_, response) = try? await URLSession.shared.data(for: head),
           let http = response as? HTTPURLResponse,
           http.statusCode == 200, http.expectedContentLength > 0 {
            return http.expectedContentLength
        }
        var ranged = URLRequest(url: url)
        ranged.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        ranged.timeoutInterval = 15
        for (k, v) in headers { ranged.setValue(v, forHTTPHeaderField: k) }
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: ranged),
              let http = response as? HTTPURLResponse else { return nil }
        bytes.task.cancel()
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Int64($0) }) {
            return size
        }
        if http.statusCode == 200, http.expectedContentLength > 0 { return http.expectedContentLength }
        return nil
    }

    static func playbackFallbackLevels(from level: String) -> [String] {
        let chain = ["jymaster", "sky", "jyeffect", "hires", "lossless", "exhigh", "standard"]
        let requested = level == "higher" ? "exhigh" : level
        return Array(chain[(chain.firstIndex(of: requested) ?? chain.count - 2)...])
    }

    /// 下载用的音质回落链：从请求档位一路降到「标准」。
    static func downloadFallbackLevels(from level: String) -> [String] {
        playbackFallbackLevels(from: level == "higher" ? "exhigh" : level)
    }

    static func songDownloadURL(id: Int, level: String, client: MusicClient = .shared) async throws -> SongURLData {
        struct Response: Decodable { let data: SongURLData? }
        var payload: [String: Any] = ["id": id, "level": level, "encodeType": "flac"]
        if level == "sky" { payload["immerseType"] = "c51" }
        let body = try await client.eapi("/song/enhance/download/url/v1", payload)
        let response = try client.decoded(Response.self, from: body)
        guard let data = response.data else { throw OfflineAudioError.unavailable }
        return data
    }

    static func downloadResource(data: SongURLData, track: Track, accountScope: String,
                                 requestedQuality: String? = nil) throws -> OfflineAudioResource {
        // 试听片段单独报错，列表里能直接显示「需要会员」而不是笼统的不可下载。
        if data.freeTrialInfo != nil { throw OfflineAudioError.needsMembership }
        guard data.id == track.id, data.code == 200,
              let md5 = data.md5?.lowercased(),
              let quality = data.level.flatMap(AudioQuality.init(rawValue:))?.rawValue
                ?? requestedQuality.map({ data.servedQualityLevel(forRequested: $0 == "jymaster" ? "lossless" : $0) }),
              let format = data.type.flatMap({ OfflineAudioFormat(rawValue: $0.lowercased()) }),
              let rawURL = data.url, var components = URLComponents(string: rawURL),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil else { throw OfflineAudioError.unavailable }
        components.scheme = "https"
        guard let url = components.url else { throw OfflineAudioError.invalidResource }
        // Some download responses omit time, and some songs (cloud drive,
        // simplified entries) omit dt or carry slightly different durations.
        // Only reject obvious short trial clips.
        let responseDuration = data.time > 0 ? Double(data.time) / 1000 : 0
        if !track.isCloud, responseDuration > 0, track.duration > 90, responseDuration < 60 {
            throw OfflineAudioError.invalidAudio
        }
        let duration = responseDuration > 0 ? responseDuration : track.duration
        guard duration > 0 else { throw OfflineAudioError.unavailable }
        let identity = OfflineAudioIdentity(accountScope: accountScope, trackID: track.id, source: Upstream.tag,
                                            quality: quality, format: format, contentMD5: md5)
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: Int64(data.size),
                                                duration: track.duration > 0 && !track.isCloud ? track.duration : duration,
                                                checksumMD5: md5)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    static func lyric(id: Int) async throws -> LyricResponse {
        if await ExtraPlatformRouter.shared.hasSong(id) {
            return try await ExtraPlatformRouter.shared.lyric(id: id)
        }
        // `/song/lyric/v1` also returns verbatim (word-by-word) `yrc`. Fall back
        // to the classic endpoint if it yields nothing usable, so plain lyrics
        // never regress.
        if let v1 = try? await eapi(LyricResponse.self, "/song/lyric/v1",
            ["id": id, "cp": false,
             "lv": 0, "kv": 0, "tv": 0, "rv": 0, "yv": 0, "ytv": 0, "yrv": 0]),
            (v1.lrc?.lyric?.isEmpty == false) || (v1.yrc?.lyric?.isEmpty == false) {
            return v1
        }
        try Task.checkCancellation()
        return try await eapi(LyricResponse.self, "/song/lyric",
                              ["id": id, "lv": -1, "kv": -1, "tv": -1, "rv": -1])
    }

    struct ChorusResponse: Decodable {
        struct Entry: Decodable {
            let startTime: Int?
            let endTime: Int?
        }
        let chorus: [Entry]?
        let data: [Entry]?
    }

    /// Fetches Netease chorus intervals (`/song/chorus`) in seconds.
    static func songChorus(id: Int) async throws -> [ChorusSegment] {
        guard id > 0 else { return [] }
        let response = try await eapi(ChorusResponse.self, "/song/chorus", ["ids": "[\(id)]"])
        let raw = response.chorus ?? response.data ?? []
        var seen = Set<Int>()
        return raw.compactMap { entry -> ChorusSegment? in
            guard let startMS = entry.startTime, let endMS = entry.endTime,
                  startMS >= 0, endMS > startMS else { return nil }
            guard seen.insert(startMS).inserted else { return nil }
            return ChorusSegment(startTime: Double(startMS) / 1000.0, endTime: Double(endMS) / 1000.0)
        }
        .sorted { $0.startTime < $1.startTime }
    }

    struct FMResponse: Decodable {
        let data: [Track]?
    }

    static func personalFM(provider: MusicPlatform? = nil) async throws -> [Track] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.recommendations(fm: true)
        }
        return try await eapi(FMResponse.self, "/v1/radio/get").data ?? []
    }

    /// Through the eapi, as the like above: the same radio endpoints, the
    /// same risk control.
    static func fmTrash(id: Int) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return
        }
        _ = try await eapi(CodeOnly.self, "/radio/trash/add",
                           ["alg": "RT", "songId": String(id), "time": "25"])
    }

    struct SimiSongResponse: Decodable {
        let songs: [Track]
    }

    static func similarSongs(id: Int, limit: Int = 30) async throws -> [Track] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        return try await eapi(SimiSongResponse.self, "/v1/discovery/simiSong",
                              ["songid": id, "limit": limit, "offset": 0]).songs
    }

    // MARK: - Albums

    static func album(id: Int) async throws -> AlbumDetailResponse {
        if await ExtraPlatformRouter.shared.hasAlbum(id) {
            return try await ExtraPlatformRouter.shared.album(id: id)
        }
        do {
            return try await eapi(AlbumDetailResponse.self, "/v1/album/\(id)")
        } catch MusicAPIError.business(404, _), MusicAPIError.http(404) {
            let data = try await client.api("/v1/album/\(id)")
            return try client.decoded(AlbumDetailResponse.self, from: data)
        }
    }

    struct NewAlbumsResponse: Decodable {
        let albums: [AlbumSummary]
    }

    static func newAlbums(area: String = "ALL", limit: Int = 30, offset: Int = 0, provider: MusicPlatform? = nil) async throws -> [AlbumSummary] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.newAlbums(limit: limit, offset: offset)
        }
        return try await eapi(NewAlbumsResponse.self, "/album/new",
                       ["area": area, "limit": limit, "offset": offset, "total": true]).albums
    }

    struct AlbumDynamicResponse: Decodable {
        let isSub: Bool?
        let subCount: Int?
    }

    static func albumDynamic(id: Int) async throws -> AlbumDynamicResponse {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            let subscribed = await MainActor.run { AccountStore.shared.likedAlbums.contains { $0.id == id } }
            return AlbumDynamicResponse(isSub: subscribed, subCount: nil)
        }
        return try await eapi(AlbumDynamicResponse.self, "/album/detail/dynamic", ["id": id])
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.subscribeAlbum(id: id, subscribe: subscribe)
            return
        }
        _ = try await eapi(CodeOnly.self, "/album/\(subscribe ? "sub" : "unsub")", ["id": id])
    }

    // MARK: - Artists

    struct ArtistResponse: Decodable {
        let artist: ArtistSummary
        let hotSongs: [Track]
    }

    static func artist(id: Int) async throws -> ArtistResponse {
        if await ExtraPlatformRouter.shared.hasArtist(id) {
            return try await ExtraPlatformRouter.shared.artist(id: id)
        }
        do {
            return try await eapi(ArtistResponse.self, "/v1/artist/\(id)")
        } catch MusicAPIError.business(404, _), MusicAPIError.http(404) {
            let data = try await client.api("/v1/artist/\(id)")
            return try client.decoded(ArtistResponse.self, from: data)
        }
    }

    struct ArtistAlbumsResponse: Decodable {
        let hotAlbums: [AlbumSummary]
        let more: Bool?
    }

    struct ArtistSongsResponse: Decodable {
        let songs: [Track]
        let more: Bool?
    }

    static func artistSongs(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistSongsResponse {
        if await ExtraPlatformRouter.shared.hasArtist(id) {
            return try await ExtraPlatformRouter.shared.artistSongs(id: id, limit: limit, offset: offset)
        }
        return try await eapi(ArtistSongsResponse.self, "/v1/artist/songs", [
            "id": id,
            "order": "hot",
            "limit": limit,
            "offset": offset,
            "private_cloud": "true",
            "work_type": 1,
        ])
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsResponse {
        if await ExtraPlatformRouter.shared.hasArtist(id) {
            return try await ExtraPlatformRouter.shared.artistAlbums(id: id, limit: limit, offset: offset)
        }
        return try await eapi(ArtistAlbumsResponse.self, "/artist/albums/\(id)",
                       ["limit": limit, "offset": offset, "total": true])
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            try await ExtraPlatformRouter.shared.subscribeArtist(id: id, subscribe: subscribe)
            return
        }
        // Through the web API: through the eapi, following is refused with
        // -460, though unfollowing is not.
        let data = try await client.api("/artist/\(subscribe ? "sub" : "unsub")",
                                        ["artistId": String(id), "artistIds": "[\(id)]"])
        _ = try client.decoded(CodeOnly.self, from: data)
    }

    struct ToplistArtistResponse: Decodable {
        struct Body: Decodable {
            let artists: [ArtistSummary]
        }

        let list: Body
    }

    static func topArtists(limit: Int = 100, provider: MusicPlatform? = nil) async throws -> [ArtistSummary] {
        if provider != .netease, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.topArtists(limit: limit)
        }
        return try await eapi(ToplistArtistResponse.self, "/toplist/artist",
                       ["type": 1, "limit": limit, "offset": 0, "total": true]).list.artists
    }

    struct SimiArtistResponse: Decodable {
        let artists: [ArtistSummary]
    }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        return try await eapi(SimiArtistResponse.self, "/discovery/simiArtist", ["artistid": id]).artists
    }

    // MARK: - Search

    enum SearchType: Int {
        case songs = 1
        case albums = 10
        case artists = 100
        case playlists = 1000
    }

    struct SearchResult: Decodable {
        let songs: [Track]?
        let albums: [AlbumSummary]?
        let artists: [ArtistSummary]?
        let playlists: [PlaylistSummary]?
        let songCount: Int?
        let albumCount: Int?
        let artistCount: Int?
        let playlistCount: Int?
    }

    struct SearchResponse: Decodable {
        let result: SearchResult?
    }

    static func search(_ keywords: String, type: SearchType,
                       limit: Int = 30, offset: Int = 0, useActivePlatform: Bool = true, using client: MusicClient = .shared) async throws -> SearchResult {
        if useActivePlatform, await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.search(keywords, type: type, limit: limit, offset: offset)
        }
        let raw = try await client.eapi("/cloudsearch/pc",
                                       ["s": keywords, "type": type.rawValue,
                                        "limit": limit, "offset": offset, "total": true])
        let resp = try client.decoded(SearchResponse.self, from: raw)
        return resp.result ?? SearchResult(songs: nil, albums: nil, artists: nil, playlists: nil,
                                           songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
    }

    struct SearchSuggestResponse: Decodable {
        struct Body: Decodable {
            let songs: [Track]?
            let artists: [ArtistSummary]?
            let albums: [AlbumSummary]?
            let playlists: [PlaylistSummary]?
        }

        let result: Body?
    }

    static func searchSuggest(_ keywords: String) async throws -> SearchSuggestResponse.Body? {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return nil
        }
        return try await eapi(SearchSuggestResponse.self, "/search/suggest/web", ["s": keywords]).result
    }

    struct SearchDefaultResponse: Decodable {
        struct Body: Decodable {
            let showKeyword: String?
            let realkeyword: String?
        }

        let data: Body?
    }

    static func searchDefaultKeyword() async throws -> String? {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return nil
        }
        return try await eapi(SearchDefaultResponse.self, "/search/defaultkeyword/get").data?.showKeyword
    }

    struct HotSearchDetailResponse: Decodable {
        struct Item: Decodable {
            let searchWord: String?
        }

        let data: [Item]?
    }

    struct HotSearchSimpleResponse: Decodable {
        struct Result: Decodable {
            struct Item: Decodable {
                let first: String?
            }

            let hots: [Item]?
        }

        let result: Result?
    }

    static func hotSearchWords(limit: Int = 30) async throws -> [String] {
        let cap = max(limit, 1)
        var seen = Set<String>()
        var result: [String] = []
        func append(_ raw: [String]) {
            for item in raw {
                guard result.count < cap else { break }
                let text = item.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, seen.insert(text).inserted { result.append(text) }
            }
        }
        if let data = try? await client.eapi("/search/hot/detail"),
           let detail = try? client.decoded(HotSearchDetailResponse.self, from: data),
           let items = detail.data, !items.isEmpty {
            append(items.compactMap(\.searchWord))
        }
        if result.count < cap,
           let data = try? await client.api("/search/hot", ["type": "1111"]),
           let resp = try? client.decoded(HotSearchSimpleResponse.self, from: data) {
            append(resp.result?.hots?.compactMap(\.first) ?? [])
        }
        if result.count < cap,
           let chart = try? await hotChartSongs(limit: max(cap + 10, 40), provider: .netease) {
            append(chart.map(\.name))
        }
        return result
    }

    // MARK: - Personalized extras

    struct PersonalizedNewsongResponse: Decodable {
        struct Item: Decodable {
            let id: Int
            let name: String?
            let song: Track?
        }

        let result: [Item]
    }

    /// 热歌榜（3778678）的歌曲，24 首。
    /// 「近期云村热播」「最近的热门歌曲」两个板块的兜底数据源；
    /// `/top/song` 在 eapi 下取不到（服务端回「接口未找到！」），所以走榜单详情。
    static func hotChartSongs(limit: Int = 24, provider: MusicPlatform? = nil) async throws -> [Track] {
        if provider != .netease, let extra = await ExtraPlatformRouter.shared.activePlatform {
            let tracks = try await ExtraPlatformRouter.shared.recommendations(fm: extra == .qishui)
            return Array(tracks.prefix(limit))
        }
        let response = try await playlistDetail(id: 3_778_678)
        return Array(response.playlist.tracks.prefix(limit))
    }

    static func personalizedNewSongs(limit: Int = 10) async throws -> [Track] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        let resp = try await eapi(PersonalizedNewsongResponse.self, "/personalized/newsong",
                                  ["type": "recommend", "limit": limit, "areaId": 0])
        return resp.result.compactMap(\.song)
    }
}

// MARK: - 听歌排行 / 私信
//
// 接口与数据形状照搬备用源码 MeloX（`NeteaseAPI+UserPlayRecords`、`NeteaseSocialAPI`）：
// 排行榜 `/v1/play/record`（type=1 最近一周、type=0 所有时间），
// 私信 `/msg/private/{users,history,send}`。这里只做文本消息，不解析分享资源。

struct PlayRecord: Decodable, Hashable {
    let song: Track
    let playCount: Int

    enum CodingKeys: String, CodingKey { case song, playCount }
}

struct PlayRecordsResponse: Decodable {
    let weekData: [PlayRecord]?
    let allData: [PlayRecord]?
}

/// 私信里出现的人（会话两端、消息收发都用这个形状）。
struct MessageContact: Decodable, Hashable {
    let userId: Int?
    let nickname: String?
    let avatarUrl: String?
    let remarkName: String?

    /// 备注优先，其次昵称；都没有时用占位名。
    var displayName: String {
        if let remark = remarkName?.trimmingCharacters(in: .whitespacesAndNewlines), !remark.isEmpty {
            return remark
        }
        if let nickname, !nickname.isEmpty { return nickname }
        return String(localized: "网易云用户", bundle: AppLanguage.bundle)
    }

    private enum CodingKeys: String, CodingKey {
        case userId, nickname, avatarUrl, remarkName
    }
}

struct PrivateConversation: Decodable, Hashable, Identifiable {
    let fromUser: MessageContact?
    let toUser: MessageContact?
    let lastMsgTime: Int64?
    /// 服务端给的是 JSON 字符串（`{"msg":"…"}`），解析失败时当纯文本。
    let lastMsg: String?
    let newMsgCount: Int?

    var id: String {
        [fromUser?.userId ?? 0, toUser?.userId ?? 0]
            .sorted()
            .map(String.init)
            .joined(separator: "-")
    }

    /// 会话对方（不是自己的那一端）。
    func peer(currentUserID: Int) -> MessageContact? {
        if let fromUser, fromUser.userId != currentUserID { return fromUser }
        if let toUser, toUser.userId != currentUserID { return toUser }
        return fromUser ?? toUser
    }

    private enum CodingKeys: String, CodingKey {
        case fromUser, toUser
        case lastMsgTime = "lastMsgTime"
        case lastMsg
        case newMsgCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromUser = try c.decodeIfPresent(MessageContact.self, forKey: .fromUser)
        toUser = try c.decodeIfPresent(MessageContact.self, forKey: .toUser)
        lastMsgTime = try c.decodeIfPresent(Int64.self, forKey: .lastMsgTime)
        lastMsg = try c.decodeIfPresent(String.self, forKey: .lastMsg)
        newMsgCount = try c.decodeIfPresent(Int.self, forKey: .newMsgCount)
    }
}

struct PrivateMessage: Decodable, Hashable {
    let messageID: Int64
    let fromUser: MessageContact?
    let toUser: MessageContact?
    let time: Int64?
    /// 同样是 JSON 字符串包裹的正文。
    let msg: String?

    func isOutgoing(currentUserID: Int) -> Bool { fromUser?.userId == currentUserID }

    var text: String { PrivateMessagePayload.text(from: msg) }

    private enum CodingKeys: String, CodingKey {
        case fromUser, toUser, time, msg, id
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fromUser = try c.decodeIfPresent(MessageContact.self, forKey: .fromUser)
        toUser = try c.decodeIfPresent(MessageContact.self, forKey: .toUser)
        time = try c.decodeIfPresent(Int64.self, forKey: .time)
        msg = try c.decodeIfPresent(String.self, forKey: .msg)
        messageID = (try? c.decodeIfPresent(Int64.self, forKey: .id)) as? Int64 ?? (time ?? 0)
    }
}

/// 私信正文解码：服务端把内容存成 `{"msg":"…","song":{…}}` 这样的字符串。
enum PrivateMessagePayload {
    static func text(from raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        guard let data = raw.data(using: .utf8),
              let wire = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return raw
        }
        if let text = (wire["msg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        if let song = wire["song"] as? [String: Any], let name = song["name"] as? String {
            return String(localized: "歌曲", bundle: AppLanguage.bundle) + " · " + name
        }
        if let playlist = wire["playlist"] as? [String: Any], let name = playlist["name"] as? String {
            return String(localized: "歌单", bundle: AppLanguage.bundle) + " · " + name
        }
        if let album = wire["album"] as? [String: Any], let name = album["name"] as? String {
            return String(localized: "专辑", bundle: AppLanguage.bundle) + " · " + name
        }
        return String(localized: "消息", bundle: AppLanguage.bundle)
    }
}

private struct PrivateConversationsResponse: Decodable {
    let msgs: [PrivateConversation]?
}

private struct PrivateUnreadConversationsResponse: Decodable {
    let msgs: [PrivateConversation]?
    let more: Bool?
}

private struct PrivateHistoryResponse: Decodable {
    let msgs: [PrivateMessage]?
}

extension MusicAPI {
    static func userPlayRecords(userID: Int, week: Bool) async throws -> [PlayRecord] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return try await ExtraPlatformRouter.shared.playRecords(week: week).map {
                PlayRecord(song: $0.song, playCount: $0.playCount)
            }
        }
        let response = try await eapi(
            PlayRecordsResponse.self,
            "/v1/play/record",
            ["uid": userID, "type": week ? 1 : 0]
        )
        return ((week ? response.weekData : response.allData) ?? []).filter { $0.song.id > 0 }
    }

    static func privateConversations(binding: String) async throws -> [PrivateConversation] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        let response = try await eapi(
            PrivateConversationsResponse.self,
            "/msg/private/users",
            ["offset": 0, "limit": 50, "total": true], requiringAuthentication: binding
        )
        return response.msgs ?? []
    }

    static func hasUnreadPrivateMessages(binding: String) async throws -> Bool {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return false
        }
        var offset = 0
        while true {
            try Task.checkCancellation()
            // shortcut: stop after 5,000 conversations; use a server unread total when available.
            guard offset < 5_000 else { throw URLError(.cannotParseResponse) }
            let response = try await eapi(
                PrivateUnreadConversationsResponse.self,
                "/msg/private/users",
                ["offset": offset, "limit": 50, "total": true], requiringAuthentication: binding
            )
            let conversations = response.msgs ?? []
            if conversations.contains(where: { ($0.newMsgCount ?? 0) > 0 }) { return true }
            guard conversations.count == 50, response.more != false else { return false }
            offset += conversations.count
        }
    }

    static func privateHistory(userID: Int, before: Int64? = nil, binding: String) async throws -> [PrivateMessage] {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            return []
        }
        // 首次加载传 time = -1：这个请求同时承担服务端已读上报（0 只会拿历史，不清未读）。
        let response = try await eapi(
            PrivateHistoryResponse.self,
            "/msg/private/history",
            ["userId": userID, "limit": 100, "time": before ?? -1, "total": true],
            requiringAuthentication: binding
        )
        return (response.msgs ?? []).sorted { ($0.time ?? 0) < ($1.time ?? 0) }
    }

    static func sendPrivateText(_ text: String, to userID: Int, binding: String) async throws {
        if await ExtraPlatformRouter.shared.activePlatform != nil {
            throw MusicProviderError.unsupported
        }
        _ = try await eapi(
            CodeOnly.self,
            "/msg/private/send",
            ["type": "text", "msg": text, "userIds": "[\(userID)]"], requiringAuthentication: binding
        )
    }
}
