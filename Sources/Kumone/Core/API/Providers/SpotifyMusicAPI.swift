import Foundation

enum SpotifyAPIError: LocalizedError {
    case authRequired(String)
    case rateLimited(String)
    case notFound(String)
    case network(String)
    case refused(String)
    case readOnly(String)
    case invalidName(String)
    case cancelled(String)
    case outdated(String)

    var errorDescription: String? {
        switch self {
        case .authRequired(let m), .rateLimited(let m), .notFound(let m),
             .network(let m), .refused(let m), .readOnly(let m),
             .invalidName(let m), .cancelled(let m), .outdated(let m):
            return m
        }
    }

    static func fromHTTP(_ status: Int) -> SpotifyAPIError {
        if status == 429 { return .rateLimited(L("Spotify 请求过于频繁，请稍后再试")) }
        if status == 401 { return .authRequired(L("Spotify 登录已失效，请重新登录")) }
        if status == 404 { return .notFound(L("Spotify 上找不到这个内容")) }
        if status >= 500 || status == 0 { return .network(L("Spotify 暂时无法访问，请稍后再试")) }
        return .refused(String(format: L("Spotify 拒绝了请求（HTTP %d）"), status))
    }
}

/// Spotify 协议客户端：覆盖登录刷新、曲库/歌单/专辑/歌手、首页推荐、探索、漫游、搜索、逐行歌词及收藏/歌单变更。
/// 注意：Spotify 不提供官方直连音频流，播放时由播放器自动走跨平台借源或自定义音源。
final class SpotifyMusicAPI: @unchecked Sendable {
    static let shared = SpotifyMusicAPI()

    static let likedPlaylistID = "liked"
    private static let queryURL = URL(string: "https://api-partner.spotify.com/pathfinder/v2/query")!
    private static let spclientBase = "https://spclient.wg.spotify.com"
    private static let madeForAccountURI = "spotify:page:0JQ5DAt0tbjZptfcdMSKl3"
    private static let renewAheadMS: Double = 60_000
    private static let pageCacheAge: TimeInterval = 60
    private static let pageRows = 500
    private static let libraryRows = 100
    private static let maxRows = 20_000
    private static let searchRows = 50
    private static let searchMaxRows = 300
    private static let songsPerChange = 100
    private static let homeRows = 10
    private static let homeSectionRows = 20
    private static let madeRows = 20
    private static let seedRows = 50
    private static let fmBatchCount = 3
    private static let fmMaxRadios = 3
    private static let maxPlaylistNameLength = 100

    private static let queries: [String: String] = [
        "profileAttributes": "53bcb064f6cd18c23f752bc324a791194d20df612d8e1239c735144ab0399ced",
        "libraryV3": "390c78e5b951029bad359785e69b07b536a509c581cbcd0aded5e5067f187455",
        "fetchLibraryTracks": "087278b20b743578a6262c2b0b4bcd20d879c503cc359a2285baf083ef944240",
        "fetchPlaylist": "cd2275433b29f7316176e7b5b5e098ae7744724e1a52d63549c76636b3257749",
        "getAlbum": "b9bfabef66ed756e5e13f68a942deb60bd4125ec1f1be8cc42769dc0259b4b10",
        "queryArtistOverview": "7f86ff63e38c24973a2842b672abe44c910c1973978dc8a4a0cb648edef34527",
        "queryArtistDiscographyAll": "5e07d323febb57b4a56a42abbf781490e58764aa45feb6e3dc0591564fc56599",
        "searchTracks": "bc1ca2fcd0ba1013a0fc88e6cc4f190af501851e3dafd3e1ef85840297694428",
        "getTrack": "612585ae06ba435ad26369870deaae23b5c8800a256cd8a57e08eddc25a37294",
        "areEntitiesInLibrary": "134337999233cc6fdd6b1e6dbf94841409f04a946c5c7b744b09ba0dfe5a85ed",
        "home": "3357ffed7961629ba92b4e0a41514e4d5004a14355c964c23ce442205c9e44a1",
        "homeSection": "d62af2714f2623c923cc9eeca4b9545b4363abaa9188a9e94e2b63b823419a2c",
        "browsePage": "f5c4e6d668f5716464a231c1cc8b22c1cbf6ad68b09929fd7de813a30581298b",
        "queryWhatsNewFeed": "3b53dede3c6054e8b7c962dd280eb6761c5d1c82b06b039f4110d76a62b4966b",
        "addToLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "removeFromLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "addItemsToRootlist": "bd9c5cae1ee80ebca05d7ed12fd394216f49a20ce72d9dc762868df0f14522ea",
        "removeItemsFromRootlist": "3422f1866532820a1d8d0560f88542dbdbd35d0377ee5ecd49593590f5f1e86b",
        "addToPlaylist": "47b2a1234b17748d332dd0431534f22450e9ecbb3d5ddcdacbd83368636a0990",
        "removeFromPlaylist": "47b2a1234b17748d332dd0431534f22450e9ecbb3d5ddcdacbd83368636a0990",
    ]

    private static let queriesWeb: [String: String] = [
        "profileAttributes": "08ffb4730af3746e04a8301396f20875dbbce10c75243803091a9274eacc8ac0",
        "libraryV3": "83c39c86ce0bd2f045ba068154ef1bf7a75483951fa1c7f1bf28a77b9540f38c",
        "fetchPlaylist": "9d10e82a075b6d371a5a8161fc8b1b802ca55971d52bb79d127a0251a432c57e",
        "getAlbum": "0b6ce3511e1b02e4a40fa95440f992acbe85080eb308af9194322d708fc1914f",
        "queryArtistOverview": "eafb1620d783ece118e72fbfede2b0064483e029d3c1aafafa1c2de0e25a89e7",
        "searchTracks": "b02683192a98dde7966b5e6655a79eeb62713eab703eda9902c932818dd52751",
        "getTrack": "e7b1bf4e95cb3d733d48b442f93006e9712fd504e8b88d7a82e6e3bac9306a6b",
        "areEntitiesInLibrary": "134337999233cc6fdd6b1e6dbf94841409f04a946c5c7b744b09ba0dfe5a85ed",
        "home": "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b",
        "homeSection": "b15801631eddd11480e2ffff75f2e7e68678c3f2fa4e9893829ee6b7dff1ff0b",
        "queryWhatsNewFeed": "d889c8c936ab192af8ced595427f5ba2acdf63478fdc0a181c8d477f8322630e",
        "addToLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "removeFromLibrary": "896ebcb47815681340860d121cb5d494e157e2a78d3950385cd54e0393c67148",
        "addToPlaylist": "b907ad6b088d5bf7680fa81198996d58398c2d55dfcdf59fcc959e0be98a418a",
        "removeFromPlaylist": "b907ad6b088d5bf7680fa81198996d58398c2d55dfcdf59fcc959e0be98a418a",
    ]

    struct ShelfSection: Sendable {
        let uri: String
        let title: String
        let playlists: [ProviderPlaylist]
        let albums: [ProviderAlbum]
    }

    struct HomeFeed: Sendable {
        let madeSections: [ShelfSection]
        let homeSections: [ShelfSection]
        let madeForYou: [ProviderPlaylist]
        let playlists: [ProviderPlaylist]
        let similarSongs: [ProviderSong]
        let dailyPlaylist: ProviderPlaylist?
        let homeAlbums: [ProviderAlbum]
    }

    struct ProfileInfo: Sendable {
        let userID: String
        let nickname: String
        let avatarURL: String
    }

    private struct FMState {
        var asked: Set<String> = []
        var gone: Set<String> = []
        var queue: [ProviderSong] = []
    }

    private let lock = NSLock()
    private var activeCredentials: [String: String]?
    private var tokenCache: [String: SpotifyTokenBundle] = [:]
    private var clientTokenCache: (token: String, clientID: String, expiresAtMS: Double)?
    private let deviceID: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private var cachedHomeSections: (at: Date, value: [ShelfSection])?
    private var cachedMadeSections: (at: Date, value: [ShelfSection])?
    private var cachedSeeds: (at: Date, value: [ProviderSong])?
    private var fmState = FMState()

    private init() {}

    // MARK: - Session Management

    static func validSession(_ credentials: [String: String]) -> Bool {
        let uid = (credentials["userid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let refresh = (credentials["refresh_token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !uid.isEmpty && !refresh.isEmpty
    }

    var isLoggedIn: Bool {
        lock.withLock { activeCredentials != nil }
    }

    func restore(_ credentials: [String: String]) throws {
        guard Self.validSession(credentials) else {
            throw SpotifyAPIError.authRequired(L("请先登录 Spotify"))
        }
        let grant = credentials["grant"] ?? credentials["userid"] ?? ""
        lock.withLock {
            let changed = activeCredentials?["grant"] != grant
            activeCredentials = credentials
            if !grant.isEmpty, tokenCache[grant] == nil,
               let access = credentials["access_token"], !access.isEmpty,
               let refresh = credentials["refresh_token"], !refresh.isEmpty {
                let exp = Double(credentials["expires_at"] ?? "") ?? 0
                tokenCache[grant] = SpotifyTokenBundle(
                    access: access,
                    refresh: refresh,
                    expiresAtMS: exp,
                    isWeb: refresh.hasPrefix(SpotifyAuthConfig.webPrefix),
                    clientID: credentials["client_id"] ?? ""
                )
            }
            if changed { resetCachesLocked() }
        }
    }

    func logout() {
        lock.withLock {
            if let grant = activeCredentials?["grant"] {
                tokenCache.removeValue(forKey: grant)
            }
            activeCredentials = nil
            resetCachesLocked()
        }
    }

    func storeTokenBundle(_ bundle: SpotifyTokenBundle, forGrant grant: String) {
        guard !grant.isEmpty else { return }
        lock.withLock { tokenCache[grant] = bundle }
    }

    private func resetCachesLocked() {
        cachedHomeSections = nil
        cachedMadeSections = nil
        cachedSeeds = nil
        fmState = FMState()
    }

    private func requireCredentials(_ override: [String: String]? = nil) throws -> [String: String] {
        if let override, !(override["refresh_token"] ?? "").isEmpty {
            return override
        }
        if let current = lock.withLock({ activeCredentials }) {
            return current
        }
        throw SpotifyAPIError.authRequired(L("请先登录 Spotify"))
    }

    private func accessToken(for credentials: [String: String], stale: String? = nil) async throws -> SpotifyTokenBundle {
        let grant = credentials["grant"] ?? credentials["userid"] ?? "default"
        let nowMS = Date().timeIntervalSince1970 * 1000
        let cached = lock.withLock { tokenCache[grant] }
        if let cached, !cached.access.isEmpty, cached.access != stale, cached.expiresAtMS - nowMS > Self.renewAheadMS {
            return cached
        }

        let refresh = cached?.refresh ?? credentials["refresh_token"] ?? ""
        guard !refresh.isEmpty else {
            throw SpotifyAPIError.authRequired(L("Spotify 登录已失效，请重新登录"))
        }

        let next: SpotifyTokenBundle
        if refresh.hasPrefix(SpotifyAuthConfig.webPrefix) {
            let spDc = String(refresh.dropFirst(SpotifyAuthConfig.webPrefix.count))
            let web = await SpotifyAuthHelper.requestWebToken(spDc: spDc)
            switch web {
            case .ok(let access, let expiresAtMS, let clientID):
                next = SpotifyTokenBundle(access: access, refresh: refresh, expiresAtMS: expiresAtMS, isWeb: true, clientID: clientID)
            case .network, .error:
                throw SpotifyAPIError.network(L("Spotify 暂时无法访问，请稍后再试"))
            default:
                throw SpotifyAPIError.authRequired(L("Spotify 登录已失效，请重新登录"))
            }
        } else {
            next = try await SpotifyAuthHelper.requestOAuthTokens(
                fields: ["grant_type": "refresh_token", "refresh_token": refresh],
                keptRefresh: refresh
            )
        }
        lock.withLock { tokenCache[grant] = next }
        return next
    }

    private func clientToken(for clientID: String, forceRefresh: Bool = false) async -> String? {
        let resolvedID = clientID.isEmpty ? "d8a5ed958d274c2e8ee717e6a4b0971d" : clientID
        let nowMS = Date().timeIntervalSince1970 * 1000
        if !forceRefresh, let cached = lock.withLock({ clientTokenCache }),
           cached.clientID == resolvedID, cached.expiresAtMS - nowMS > Self.renewAheadMS {
            return cached.token
        }
        guard let fetched = await SpotifyAuthHelper.requestClientToken(clientID: resolvedID, deviceID: deviceID) else {
            return nil
        }
        lock.withLock { clientTokenCache = (fetched.token, resolvedID, fetched.expiresAtMS) }
        return fetched.token
    }

    // MARK: - Core Network & GraphQL

    private static var acceptLanguage: String {
        AppLanguage.isChinese ? "zh-CN" : "en"
    }

    private func sendJSON(
        url: URL,
        method: String = "GET",
        jsonBody: [String: Any]? = nil,
        extraHeaders: [String: String] = [:],
        allow404Nil: Bool = false,
        credentials: [String: String]? = nil
    ) async throws -> [String: Any]? {
        let cred = try requireCredentials(credentials)
        func execute(bundle: SpotifyTokenBundle, clientTok: String?) async throws -> (Data, Int) {
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = 18
            req.setValue(SpotifyAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue(Self.acceptLanguage, forHTTPHeaderField: "Accept-Language")
            req.setValue("Bearer \(bundle.access)", forHTTPHeaderField: "Authorization")
            req.setValue("WebPlayer", forHTTPHeaderField: "app-platform")
            req.setValue(SpotifyAuthConfig.webAppVersion, forHTTPHeaderField: "spotify-app-version")
            req.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
            req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
            if let clientTok, !clientTok.isEmpty {
                req.setValue(clientTok, forHTTPHeaderField: "client-token")
            }
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if let jsonBody {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
            } catch {
                throw SpotifyAPIError.network(L("Spotify 暂时无法访问，请稍后再试"))
            }
        }

        var bundle = try await accessToken(for: cred)
        var ctok = bundle.isWeb ? await clientToken(for: bundle.clientID) : nil
        var (data, status) = try await execute(bundle: bundle, clientTok: ctok)
        if status == 401 {
            bundle = try await accessToken(for: cred, stale: bundle.access)
            ctok = bundle.isWeb ? await clientToken(for: bundle.clientID) : nil
            (data, status) = try await execute(bundle: bundle, clientTok: ctok)
        } else if status == 403 && bundle.isWeb {
            ctok = await clientToken(for: bundle.clientID, forceRefresh: true)
            (data, status) = try await execute(bundle: bundle, clientTok: ctok)
        }
        if status == 404 && allow404Nil { return nil }
        guard (200..<300).contains(status) else {
            throw SpotifyAPIError.fromHTTP(status)
        }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func ask(
        _ operationName: String,
        variables: [String: Any],
        credentials: [String: String]? = nil
    ) async throws -> (data: [String: Any]?, refused: Bool) {
        func run(hash: String) async throws -> [String: Any] {
            let payload: [String: Any] = [
                "variables": variables,
                "operationName": operationName,
                "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
            ]
            return try await sendJSON(url: Self.queryURL, method: "POST", jsonBody: payload, credentials: credentials) ?? [:]
        }

        func isPersistedMissing(_ errors: [[String: Any]]) -> Bool {
            errors.contains { err in
                let msg = (err["message"] as? String) ?? ((err["extensions"] as? [String: Any])?["code"] as? String) ?? ""
                return msg.localizedCaseInsensitiveContains("PersistedQueryNotFound")
            }
        }

        guard let primary = Self.queriesWeb[operationName] ?? Self.queries[operationName] else {
            throw SpotifyAPIError.outdated(L("Spotify 接口不受支持"))
        }
        let fallback = (primary == Self.queriesWeb[operationName]) ? Self.queries[operationName] : Self.queriesWeb[operationName]
        var body = try await run(hash: primary)
        var errors = body["errors"] as? [[String: Any]] ?? []
        if isPersistedMissing(errors), let fallback, fallback != primary {
            let again = try await run(hash: fallback)
            let againErrors = again["errors"] as? [[String: Any]] ?? []
            if !isPersistedMissing(againErrors) {
                body = again
                errors = againErrors
            }
        }
        if isPersistedMissing(errors) {
            throw SpotifyAPIError.outdated(L("Spotify 更换了接口，请更新应用"))
        }
        return (body["data"] as? [String: Any], !errors.isEmpty)
    }

    private func query(
        _ operationName: String,
        variables: [String: Any],
        credentials: [String: String]? = nil
    ) async throws -> [String: Any] {
        let res = try await ask(operationName, variables: variables, credentials: credentials)
        guard let data = res.data else {
            throw SpotifyAPIError.refused(L("Spotify 没有返回内容"))
        }
        return data
    }

    private func mutate(_ operationName: String, variables: [String: Any]) async throws {
        let res = try await ask(operationName, variables: variables)
        guard !res.refused, let data = res.data, !data.isEmpty,
              !data.values.contains(where: { $0 is NSNull }) else {
            throw SpotifyAPIError.refused(L("Spotify 没有接受这次修改"))
        }
    }

    // MARK: - URI & Mapping Helpers

    static func isValidSpotifyID(_ id: String) -> Bool {
        id.count == 22 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func extractID(fromURI uri: String?, kind: String) -> String? {
        guard let uri, !uri.isEmpty else { return nil }
        let parts = uri.split(separator: ":")
        guard parts.count >= 3, parts[0] == "spotify" else { return nil }
        if parts.count == 3, parts[1] == Substring(kind) {
            let id = String(parts[2])
            return isValidSpotifyID(id) ? id : nil
        }
        if parts.count == 5, parts[1] == "user", parts[3] == Substring(kind) {
            let id = String(parts[4])
            return isValidSpotifyID(id) ? id : nil
        }
        return nil
    }

    static func uri(kind: String, id: String) throws -> String {
        guard isValidSpotifyID(id) else {
            throw SpotifyAPIError.notFound(L("这不是有效的 Spotify 内容"))
        }
        return "spotify:\(kind):\(id)"
    }

    static func linkedPlaylistID(in text: String) -> String? {
        let pattern = #"(?:open\.spotify\.com/(?:intl-[\w-]+/)?(?:embed/)?playlist/|spotify:(?:user:[^:\s]+:)?playlist:)([0-9A-Za-z]{22})(?![0-9A-Za-z])"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    private static func bestImageURL(_ sources: Any?) -> URL? {
        guard let arr = sources as? [[String: Any]] else { return nil }
        var bestURL: String?
        var bestWidth = -1
        for item in arr {
            guard let raw = item["url"] as? String, !raw.isEmpty else { continue }
            let w = item["width"] as? Int ?? 0
            if bestURL == nil || w > bestWidth {
                bestURL = raw
                bestWidth = w
            }
        }
        return bestURL.flatMap(URL.init(string:))
    }

    private static func stripHTML(_ html: String?) -> String {
        guard let html, !html.isEmpty else { return "" }
        return html
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
    }

    private static func parseArtists(_ items: Any?) -> [ProviderArtist] {
        guard let rows = items as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let profile = row["profile"] as? [String: Any],
                  let name = profile["name"] as? String, !name.isEmpty else { return nil }
            let id = extractID(fromURI: row["uri"] as? String, kind: "artist") ?? ""
            return ProviderArtist(id: id, name: name, coverURL: nil, source: .spotify)
        }
    }

    private static func parseSong(_ track: [String: Any]?, fallbackURI: String? = nil, albumOverride: ProviderAlbum? = nil) -> ProviderSong? {
        guard let track,
              let title = track["name"] as? String, !title.isEmpty else { return nil }
        if let typename = track["__typename"] as? String, typename != "Track" { return nil }
        guard let trackID = extractID(fromURI: (track["uri"] as? String) ?? fallbackURI, kind: "track") else { return nil }

        let artistItems = (track["artists"] as? [String: Any])?["items"]
        let artistList = parseArtists(artistItems)
        let artistNames = artistList.map(\.name).joined(separator: " / ")

        let albumDict = track["albumOfTrack"] as? [String: Any] ?? [:]
        let albumID = albumOverride?.id ?? extractID(fromURI: albumDict["uri"] as? String, kind: "album")
        let albumName = albumOverride?.name ?? (albumDict["name"] as? String ?? "")
        let coverURL = albumOverride?.coverURL ?? bestImageURL((albumDict["coverArt"] as? [String: Any])?["sources"])

        let durationDict = (track["duration"] as? [String: Any]) ?? (track["trackDuration"] as? [String: Any]) ?? [:]
        let durationMS = (durationDict["totalMilliseconds"] as? Double)
            ?? Double(durationDict["totalMilliseconds"] as? Int ?? 0)

        let ref = SpotifyTrackReference(
            trackID: trackID,
            albumID: albumID,
            artists: artistList.isEmpty ? nil : artistList
        )
        let numericID = PlatformMusicAPI.identifier(provider: .spotify, kind: "song", value: "spotify-\(trackID)")
        return ProviderSong(
            id: numericID,
            name: title,
            artists: artistNames,
            album: albumName,
            coverURL: coverURL,
            duration: max(0, durationMS / 1000.0),
            source: .spotify,
            spotify: ref
        )
    }

    private static func parsePlaylist(_ item: [String: Any]?) -> ProviderPlaylist? {
        guard let item else { return nil }
        if let typename = item["__typename"] as? String, typename != "Playlist" { return nil }
        guard let playlistID = extractID(fromURI: item["uri"] as? String, kind: "playlist") else { return nil }
        let owner = ((item["ownerV2"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
        let images = ((item["images"] as? [String: Any])?["items"] as? [[String: Any]])?.first ?? [:]
        let count = ((item["content"] as? [String: Any])?["totalCount"] as? Int) ?? 0
        let canEdit = ((item["currentUserCapabilities"] as? [String: Any])?["canEditItems"] as? Bool) ?? false
        let name = (item["name"] as? String) ?? ""
        let creator = (owner["name"] as? String) ?? ""
        let desc = stripHTML(item["description"] as? String)

        let numericID = PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: playlistID)
        var pl = ProviderPlaylist(
            id: numericID,
            name: name,
            coverURL: bestImageURL(images["sources"]),
            trackCount: count,
            source: .spotify
        )
        pl.spotify = SpotifyPlaylistReference(playlistID: playlistID, description: desc.isEmpty ? nil : desc, isLiked: false)
        pl.isOwned = canEdit
        pl.isSubscribed = !canEdit
        if !creator.isEmpty {
            pl.ownerID = creator
        }
        return pl
    }

    private static func parseAlbum(_ item: [String: Any]?) -> ProviderAlbum? {
        guard let item else { return nil }
        if let typename = item["__typename"] as? String, typename != "Album" { return nil }
        guard let albumID = extractID(fromURI: item["uri"] as? String, kind: "album") else { return nil }
        let artists = parseArtists((item["artists"] as? [String: Any])?["items"])
        let cover = bestImageURL((item["coverArt"] as? [String: Any])?["sources"])
        let tracksObj = (item["tracksV2"] as? [String: Any]) ?? (item["tracks"] as? [String: Any]) ?? [:]
        let trackCount = tracksObj["totalCount"] as? Int
        let dateObj = item["date"] as? [String: Any] ?? [:]
        var releaseMS: Int?
        if let iso = dateObj["isoString"] as? String,
           let date = ISO8601DateFormatter().date(from: iso) {
            releaseMS = Int(date.timeIntervalSince1970 * 1000)
        } else if let year = dateObj["year"] as? Int, year > 1900 {
            var comps = DateComponents()
            comps.year = year; comps.month = 1; comps.day = 1
            if let date = Calendar(identifier: .gregorian).date(from: comps) {
                releaseMS = Int(date.timeIntervalSince1970 * 1000)
            }
        }
        return ProviderAlbum(
            id: albumID,
            name: (item["name"] as? String) ?? "",
            artistName: artists.map(\.name).joined(separator: " / "),
            coverURL: cover,
            source: .spotify,
            trackCount: trackCount,
            releaseDateMS: releaseMS
        )
    }

    // MARK: - Profile

    func readProfile(credentials: [String: String]? = nil) async throws -> ProfileInfo {
        let data = try await query("profileAttributes", variables: [:], credentials: credentials)
        guard let profile = (data["me"] as? [String: Any])?["profile"] as? [String: Any],
              let username = profile["username"] as? String, !username.isEmpty else {
            throw SpotifyAPIError.authRequired(L("Spotify 没有返回账号信息"))
        }
        let hashed = String(SpotifyAuthHelper.sha256Hex("coda-spotify:\(username)").prefix(24))
        let name = (profile["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Spotify"
        let avatar = Self.bestImageURL((profile["avatar"] as? [String: Any])?["sources"])?.absoluteString ?? ""
        return ProfileInfo(userID: hashed, nickname: name, avatarURL: avatar)
    }

    func refreshedProfile(credentials: [String: String]) async -> (nickname: String?, avatar: String?) {
        guard let info = try? await readProfile(credentials: credentials) else { return (nil, nil) }
        return (info.nickname, info.avatarURL)
    }

    // MARK: - Library & Catalog

    private func readLikedPage(offset: Int, limit: Int) async throws -> (rows: [[String: Any]], total: Int) {
        let data = try await query("fetchLibraryTracks", variables: ["offset": offset, "limit": limit])
        guard let tracks = ((data["me"] as? [String: Any])?["library"] as? [String: Any])?["tracks"] as? [String: Any],
              let items = tracks["items"] as? [[String: Any]] else {
            throw SpotifyAPIError.refused(L("Spotify 没有返回喜欢的歌曲"))
        }
        return (items, tracks["totalCount"] as? Int ?? items.count)
    }

    func getLikedSongs() async throws -> [ProviderSong] {
        let first = try await readLikedPage(offset: 0, limit: Self.pageRows)
        var all = first.rows
        let step = first.rows.count
        let end = min(first.total, Self.maxRows)
        if step > 0, end > step {
            var offset = step
            while offset < end {
                let page = try await readLikedPage(offset: offset, limit: step)
                if page.rows.isEmpty { break }
                all.append(contentsOf: page.rows)
                offset += page.rows.count
            }
        }
        return all.compactMap { row in
            let trackWrap = row["track"] as? [String: Any]
            return Self.parseSong(trackWrap?["data"] as? [String: Any], fallbackURI: trackWrap?["_uri"] as? String)
        }
    }

    private func likedPlaylistCard() async throws -> ProviderPlaylist {
        let page = try await readLikedPage(offset: 0, limit: 1)
        let latest = page.rows.first.flatMap { row -> ProviderSong? in
            let wrap = row["track"] as? [String: Any]
            return Self.parseSong(wrap?["data"] as? [String: Any], fallbackURI: wrap?["_uri"] as? String)
        }
        let numericID = PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: Self.likedPlaylistID)
        var pl = ProviderPlaylist(
            id: numericID,
            name: L("已点赞的歌曲"),
            coverURL: latest?.coverURL,
            trackCount: page.total,
            source: .spotify
        )
        pl.spotify = SpotifyPlaylistReference(playlistID: Self.likedPlaylistID, description: nil, isLiked: true)
        pl.isOwned = true
        pl.isSubscribed = false
        return pl
    }

    private func readLibraryItems(kind: String) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        var offset = 0
        while offset < Self.maxRows {
            let vars: [String: Any] = [
                "filters": [kind],
                "order": NSNull(),
                "textFilter": "",
                "features": [String](),
                "limit": Self.libraryRows,
                "offset": offset,
                "flatten": true,
                "expandedFolders": [String](),
                "folderUri": NSNull(),
                "includeFoldersWhenFlattening": true,
            ]
            let data = try await query("libraryV3", variables: vars)
            guard let lib = (data["me"] as? [String: Any])?["libraryV3"] as? [String: Any],
                  let items = lib["items"] as? [[String: Any]] else {
                throw SpotifyAPIError.refused(L("Spotify 没有返回音乐库"))
            }
            all.append(contentsOf: items)
            let total = lib["totalCount"] as? Int ?? all.count
            if items.isEmpty || all.count >= total { break }
            offset += items.count
        }
        return all.compactMap { ($0["item"] as? [String: Any])?["data"] as? [String: Any] }
    }

    func getUserPlaylists() async throws -> [ProviderPlaylist] {
        async let liked = likedPlaylistCard()
        async let rawItems = readLibraryItems(kind: "Playlists")
        let (likedCard, items) = try await (liked, rawItems)
        let others = items.compactMap { Self.parsePlaylist($0) }
        return [likedCard] + others
    }

    func getUserAlbums() async throws -> [ProviderAlbum] {
        let items = try await readLibraryItems(kind: "Albums")
        return items.compactMap { Self.parseAlbum($0) }
    }

    private func readPlaylistPage(id: String, offset: Int, limit: Int, whole: Bool = false) async throws -> [String: Any] {
        let vars: [String: Any] = [
            "uri": try Self.uri(kind: "playlist", id: id),
            "offset": offset,
            "limit": limit,
            "enableWatchFeedEntrypoint": false,
        ]
        let ans = try await ask("fetchPlaylist", variables: vars)
        let found = ans.data?["playlistV2"] as? [String: Any]
        let content = found?["content"] as? [String: Any]
        if whole, (ans.refused || found == nil || (content?["items"] as? [[String: Any]]) == nil || (content?["totalCount"] as? Int) == nil) {
            throw SpotifyAPIError.refused(L("Spotify 没有返回完整歌单，未作修改"))
        }
        guard let found, content != nil else {
            throw SpotifyAPIError.notFound(L("找不到这个 Spotify 歌单，可能已删除或设为私密"))
        }
        return found
    }

    private func readAllPlaylistRows(id: String, whole: Bool = false) async throws -> (head: [String: Any], rows: [[String: Any]]) {
        let first = try await readPlaylistPage(id: id, offset: 0, limit: Self.pageRows, whole: whole)
        let firstContent = first["content"] as? [String: Any] ?? [:]
        var rows = firstContent["items"] as? [[String: Any]] ?? []
        let total = min(firstContent["totalCount"] as? Int ?? rows.count, Self.maxRows)
        let step = rows.count
        if step > 0, total > step {
            var offset = step
            while offset < total {
                let page = try await readPlaylistPage(id: id, offset: offset, limit: step, whole: whole)
                let items = (page["content"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
                if items.isEmpty { break }
                rows.append(contentsOf: items)
                offset += items.count
            }
        }
        return (first, rows)
    }

    func getPlaylistDetail(playlistID: String, isLiked: Bool = false) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        if isLiked || playlistID == Self.likedPlaylistID {
            let songs = try await getLikedSongs()
            let numericID = PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: Self.likedPlaylistID)
            var pl = ProviderPlaylist(
                id: numericID,
                name: L("已点赞的歌曲"),
                coverURL: songs.first?.coverURL,
                trackCount: songs.count,
                source: .spotify
            )
            pl.spotify = SpotifyPlaylistReference(playlistID: Self.likedPlaylistID, description: nil, isLiked: true)
            pl.isOwned = true
            pl.isSubscribed = false
            return (pl, songs)
        }
        if !isLoggedIn {
            return try await getPublicPlaylist(id: playlistID)
        }
        let (head, rows) = try await readAllPlaylistRows(id: playlistID)
        var card = Self.parsePlaylist(head) ?? ProviderPlaylist(
            id: PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: playlistID),
            name: (head["name"] as? String) ?? "Spotify",
            coverURL: nil,
            trackCount: rows.count,
            source: .spotify
        )
        let songs = rows.compactMap { row -> ProviderSong? in
            let itemV2 = row["itemV2"] as? [String: Any]
            return Self.parseSong(itemV2?["data"] as? [String: Any])
        }
        card.isSubscribed = (head["following"] as? Bool == true) && (card.isOwned != true)
        return (card, songs)
    }

    func getPublicPlaylist(id: String) async throws -> (playlist: ProviderPlaylist, songs: [ProviderSong]) {
        _ = try Self.uri(kind: "playlist", id: id)
        guard let url = URL(string: "https://open.spotify.com/embed/playlist/\(id)") else {
            throw SpotifyAPIError.notFound(L("找不到这个公开歌单，私密歌单需要登录 Spotify"))
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let html = String(data: data, encoding: .utf8) else {
            throw SpotifyAPIError.fromHTTP(status)
        }
        let pattern = #"<script id="__NEXT_DATA__"[^>]*>([\s\S]*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html),
              let jsonData = String(html[range]).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let props = root["props"] as? [String: Any],
              let pageProps = props["pageProps"] as? [String: Any],
              let state = pageProps["state"] as? [String: Any],
              let stateData = state["data"] as? [String: Any],
              let entity = stateData["entity"] as? [String: Any],
              let trackList = entity["trackList"] as? [[String: Any]] else {
            throw SpotifyAPIError.notFound(L("找不到这个公开歌单，私密歌单需要登录 Spotify"))
        }

        let songs: [ProviderSong] = trackList.compactMap { row in
            guard let trackID = Self.extractID(fromURI: row["uri"] as? String, kind: "track"),
                  let title = row["title"] as? String, !title.isEmpty else { return nil }
            let durationMS = (row["duration"] as? Double) ?? Double(row["duration"] as? Int ?? 0)
            let subtitle = (row["subtitle"] as? String) ?? ""
            let artistNames = subtitle.components(separatedBy: ",\u{00A0}").filter { !$0.isEmpty }
            let artists = artistNames.map { ProviderArtist(id: "", name: $0, coverURL: nil, source: .spotify) }
            let numID = PlatformMusicAPI.identifier(provider: .spotify, kind: "song", value: "spotify-\(trackID)")
            return ProviderSong(
                id: numID,
                name: title,
                artists: artistNames.joined(separator: " / "),
                album: "",
                coverURL: nil,
                duration: max(0, durationMS / 1000.0),
                source: .spotify,
                spotify: SpotifyTrackReference(trackID: trackID, albumID: nil, artists: artists.isEmpty ? nil : artists)
            )
        }
        let numID = PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: id)
        var card = ProviderPlaylist(
            id: numID,
            name: (entity["name"] as? String) ?? (entity["title"] as? String) ?? "Spotify",
            coverURL: Self.bestImageURL((entity["coverArt"] as? [String: Any])?["sources"]),
            trackCount: songs.count,
            source: .spotify
        )
        card.spotify = SpotifyPlaylistReference(playlistID: id, description: nil, isLiked: false)
        card.isOwned = false
        return (card, songs)
    }

    func getAlbumDetail(id: String) async throws -> (album: ProviderAlbum, songs: [ProviderSong]) {
        let uri = try Self.uri(kind: "album", id: id)
        var card: ProviderAlbum?
        var rows: [[String: Any]] = []
        var offset = 0
        while offset < Self.maxRows {
            let data = try await query("getAlbum", variables: ["uri": uri, "locale": "", "offset": offset, "limit": Self.libraryRows])
            guard let union = data["albumUnion"] as? [String: Any],
                  let parsed = Self.parseAlbum(union) else {
                throw SpotifyAPIError.notFound(L("找不到这张 Spotify 专辑"))
            }
            if card == nil { card = parsed }
            let tracksObj = union["tracksV2"] as? [String: Any] ?? [:]
            let items = tracksObj["items"] as? [[String: Any]] ?? []
            rows.append(contentsOf: items)
            let total = tracksObj["totalCount"] as? Int ?? rows.count
            if items.isEmpty || rows.count >= total { break }
            offset += items.count
        }
        guard let albumCard = card else { throw SpotifyAPIError.notFound(L("找不到这张 Spotify 专辑")) }
        let songs = rows.compactMap { Self.parseSong($0["track"] as? [String: Any], albumOverride: albumCard) }
        return (albumCard, songs)
    }

    func getArtistDetail(id: String) async throws -> (artist: ProviderArtist, songs: [ProviderSong], albumCount: Int) {
        let uri = try Self.uri(kind: "artist", id: id)
        let data = try await query("queryArtistOverview", variables: ["uri": uri, "locale": "", "preReleaseV2": false])
        guard let union = data["artistUnion"] as? [String: Any],
              let profile = union["profile"] as? [String: Any],
              let name = profile["name"] as? String, !name.isEmpty else {
            throw SpotifyAPIError.notFound(L("找不到这位 Spotify 歌手"))
        }
        let avatar = Self.bestImageURL(((union["visuals"] as? [String: Any])?["avatarImage"] as? [String: Any])?["sources"])
        let works = union["discography"] as? [String: Any] ?? [:]
        let albumsCount = ((works["albums"] as? [String: Any])?["totalCount"] as? Int ?? 0)
            + ((works["singles"] as? [String: Any])?["totalCount"] as? Int ?? 0)
        let topRows = (works["topTracks"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
        let songs = topRows.compactMap { Self.parseSong($0["track"] as? [String: Any]) }
        let artist = ProviderArtist(id: id, name: name, coverURL: avatar, source: .spotify)
        return (artist, songs, albumsCount)
    }

    func getArtistAlbums(id: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderAlbum] {
        let uri = try Self.uri(kind: "artist", id: id)
        let data = try await query("queryArtistDiscographyAll", variables: [
            "uri": uri,
            "offset": offset,
            "limit": min(max(limit, 1), Self.libraryRows),
            "order": "DATE_DESC",
        ])
        let all = (((data["artistUnion"] as? [String: Any])?["discography"] as? [String: Any])?["all"] as? [String: Any]) ?? [:]
        let rows = all["items"] as? [[String: Any]] ?? []
        return rows.compactMap { row in
            let first = ((row["releases"] as? [String: Any])?["items"] as? [[String: Any]])?.first
            return Self.parseAlbum(first)
        }
    }

    // MARK: - Search & Lyrics

    func searchSongs(keyword: String, limit: Int = 30, offset: Int = 0) async throws -> [ProviderSong] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let targetCount = min(offset + max(limit, 1), Self.searchMaxRows)
        var collected: [ProviderSong] = []
        var seen = Set<String>()
        var asked = 0

        while collected.count < targetCount && asked < Self.searchMaxRows {
            let pageLimit = min(max(limit, 1), Self.searchRows)
            let data = try await query("searchTracks", variables: [
                "searchTerm": trimmed,
                "offset": asked,
                "limit": pageLimit,
                "includePreReleases": false,
                "numberOfTopResults": 20,
                "includeAudiobooks": true,
                "includeAuthors": false,
            ])
            let items = ((data["searchV2"] as? [String: Any])?["tracksV2"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
            var fresh = 0
            for row in items {
                guard let song = Self.parseSong((row["item"] as? [String: Any])?["data"] as? [String: Any]),
                      let tid = song.spotify?.trackID, seen.insert(tid).inserted else { continue }
                collected.append(song)
                fresh += 1
            }
            asked += items.count
            if fresh == 0 || items.isEmpty { break }
        }
        guard offset < collected.count else { return [] }
        return Array(collected[offset..<min(offset + limit, collected.count)])
    }

    func searchPlaylists(keyword: String) async throws -> [ProviderPlaylist] {
        guard let pid = Self.linkedPlaylistID(in: keyword) else { return [] }
        if isLoggedIn {
            let head = try await readPlaylistPage(id: pid, offset: 0, limit: 1)
            return Self.parsePlaylist(head).map { [$0] } ?? []
        }
        let pub = try await getPublicPlaylist(id: pid)
        return [pub.playlist]
    }

    func getLyrics(trackID: String) async throws -> String? {
        _ = try Self.uri(kind: "track", id: trackID)
        guard let url = URL(string: "\(Self.spclientBase)/color-lyrics/v2/track/\(trackID)?format=json&vocalRemoval=false&market=from_token") else {
            return nil
        }
        guard let body = try await sendJSON(
            url: url,
            extraHeaders: ["app-platform": "WebPlayer"],
            allow404Nil: true
        ) else { return nil }
        let lyrics = body["lyrics"] as? [String: Any] ?? [:]
        guard (lyrics["syncType"] as? String) == "LINE_SYNCED",
              let lines = lyrics["lines"] as? [[String: Any]] else { return nil }
        let formatted: [String] = lines.compactMap { line in
            let words = ((line["words"] as? String) ?? "")
                .replacingOccurrences(of: #"\s*\n\s*"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return nil }
            let ms = Int((line["startTimeMs"] as? String) ?? "") ?? (line["startTimeMs"] as? Int) ?? 0
            return "\(Self.lrcTimestamp(ms))\(words)"
        }
        return formatted.isEmpty ? nil : formatted.joined(separator: "\n")
    }

    private static func lrcTimestamp(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let mins = clamped / 60_000
        let secs = (clamped / 1_000) % 60
        let cs = (clamped / 10) % 100
        return String(format: "[%02d:%02d.%02d]", mins, secs, cs)
    }

    // MARK: - Home, Explore, New Albums & Personal FM

    private static func parseShelf(_ section: [String: Any]) -> ShelfSection? {
        let uri = section["uri"] as? String ?? ""
        let title = ((section["data"] as? [String: Any])?["title"] as? [String: Any])?["transformedLabel"] as? String ?? ""
        let items = ((section["sectionItems"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
        let playlists = items.compactMap { row -> ProviderPlaylist? in
            Self.parsePlaylist((row["content"] as? [String: Any])?["data"] as? [String: Any])
        }
        let albums = items.compactMap { row -> ProviderAlbum? in
            Self.parseAlbum((row["content"] as? [String: Any])?["data"] as? [String: Any])
        }
        guard !uri.isEmpty, (!playlists.isEmpty || !albums.isEmpty) else { return nil }
        return ShelfSection(uri: uri, title: title, playlists: playlists, albums: albums)
    }

    private func fetchHomeSections(refresh: Bool = false) async throws -> [ShelfSection] {
        if !refresh, let cached = lock.withLock({ cachedHomeSections }),
           Date().timeIntervalSince(cached.at) < Self.pageCacheAge {
            return cached.value
        }
        let tz = TimeZone.current.identifier.isEmpty ? "UTC" : TimeZone.current.identifier
        let data = try await query("home", variables: [
            "timeZone": tz,
            "sp_t": "",
            "facet": "",
            "sectionItemsLimit": Self.homeRows,
        ])
        guard let items = (((data["home"] as? [String: Any])?["sectionContainer"] as? [String: Any])?["sections"] as? [String: Any])?["items"] as? [[String: Any]] else {
            throw SpotifyAPIError.refused(L("Spotify 没有返回首页推荐"))
        }
        let sections = items.compactMap { Self.parseShelf($0) }
        lock.withLock { cachedHomeSections = (Date(), sections) }
        return sections
    }

    private func fetchMadeSections(refresh: Bool = false) async throws -> [ShelfSection] {
        if !refresh, let cached = lock.withLock({ cachedMadeSections }),
           Date().timeIntervalSince(cached.at) < Self.pageCacheAge {
            return cached.value
        }
        let data = try await query("browsePage", variables: [
            "uri": Self.madeForAccountURI,
            "pagePagination": ["offset": 0, "limit": 20],
            "sectionPagination": ["offset": 0, "limit": Self.madeRows],
            "browseEndUserIntegration": "INTEGRATION_WEB_PLAYER",
            "includeEpisodeContentRatingsV2": true,
        ])
        guard let items = ((data["browse"] as? [String: Any])?["sections"] as? [String: Any])?["items"] as? [[String: Any]] else {
            throw SpotifyAPIError.refused(L("Spotify 没有返回专属歌单"))
        }
        let sections = items.compactMap { Self.parseShelf($0) }
        lock.withLock { cachedMadeSections = (Date(), sections) }
        return sections
    }

    private static func dedupPlaylists(_ sections: [ShelfSection]) -> [ProviderPlaylist] {
        var seen = Set<String>()
        var out: [ProviderPlaylist] = []
        for s in sections {
            for p in s.playlists {
                let key = p.spotify?.playlistID ?? String(p.id)
                if seen.insert(key).inserted { out.append(p) }
            }
        }
        return out
    }

    private func likedSeeds() async throws -> [ProviderSong] {
        if let cached = lock.withLock({ cachedSeeds }),
           Date().timeIntervalSince(cached.at) < Self.pageCacheAge {
            return cached.value
        }
        let page = try await readLikedPage(offset: 0, limit: Self.seedRows)
        let songs = page.rows.compactMap { row -> ProviderSong? in
            let wrap = row["track"] as? [String: Any]
            return Self.parseSong(wrap?["data"] as? [String: Any], fallbackURI: wrap?["_uri"] as? String)
        }
        lock.withLock { cachedSeeds = (Date(), songs) }
        return songs
    }

    private func radioSongs(for trackID: String) async throws -> [ProviderSong] {
        let uri = try Self.uri(kind: "track", id: trackID)
        guard let url = URL(string: "\(Self.spclientBase)/inspiredby-mix/v2/seed_to_playlist/\(uri)?response-format=json") else {
            return []
        }
        guard let body = try await sendJSON(url: url, allow404Nil: true),
              let media = (body["mediaItems"] as? [[String: Any]])?.first,
              let pid = Self.extractID(fromURI: media["uri"] as? String, kind: "playlist") else {
            return []
        }
        let detail = try await getPlaylistDetail(playlistID: pid)
        return detail.songs.filter { $0.spotify?.trackID != trackID }
    }

    func getHomeFeed(refresh: Bool = false) async throws -> HomeFeed {
        async let madeTask = try? fetchMadeSections(refresh: refresh)
        async let homeTask = try? fetchHomeSections(refresh: refresh)
        async let similarTask: [ProviderSong] = {
            guard let seeds = try? await likedSeeds(), let seed = seeds.randomElement(),
                  let tid = seed.spotify?.trackID else { return [] }
            return (try? await radioSongs(for: tid)) ?? []
        }()

        let made = (await madeTask) ?? []
        let home = (await homeTask) ?? []
        let similar = await similarTask
        let madePlaylists = Self.dedupPlaylists(made)
        let daily = madePlaylists.first { ($0.spotify?.playlistID ?? "").hasPrefix("37i9dQZF1E3") }
        let playlists = Self.dedupPlaylists(home)
        var seenAlbum = Set<String>()
        let homeAlbums = (home + made).flatMap(\.albums).filter { seenAlbum.insert($0.id).inserted }
        let categorizedMade = made.filter { !$0.playlists.isEmpty }
        let categorizedHome = home.filter { !$0.playlists.isEmpty }
        return HomeFeed(
            madeSections: categorizedMade,
            homeSections: categorizedHome,
            madeForYou: madePlaylists,
            playlists: playlists,
            similarSongs: similar,
            dailyPlaylist: daily,
            homeAlbums: homeAlbums
        )
    }

    func getDailySongs() async throws -> [ProviderSong] {
        let made = Self.dedupPlaylists(try await fetchMadeSections(refresh: false))
        guard let daily = made.first(where: { ($0.spotify?.playlistID ?? "").hasPrefix("37i9dQZF1E3") }) ?? made.first,
              let pid = daily.spotify?.playlistID else {
            return []
        }
        return try await getPlaylistDetail(playlistID: pid).songs
    }

    func getRecommendedPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        let made = (try? await fetchMadeSections(refresh: false)) ?? []
        let home = (try? await fetchHomeSections(refresh: false)) ?? []
        return Array(Self.dedupPlaylists(made + home).prefix(limit))
    }

    func getNewAlbums(limit: Int = 30, offset: Int = 0) async throws -> [ProviderAlbum] {
        let data = try await query("queryWhatsNewFeed", variables: [
            "offset": offset,
            "limit": limit,
            "onlyUnPlayedItems": false,
            "includedContentTypes": ["ALBUM"],
        ])
        guard let items = (data["whatsNewFeedItems"] as? [String: Any])?["items"] as? [[String: Any]] else {
            throw SpotifyAPIError.refused(L("Spotify 没有返回新专辑"))
        }
        return items.compactMap { Self.parseAlbum(($0["content"] as? [String: Any])?["data"] as? [String: Any]) }
    }

    func getPersonalFM() async throws -> [ProviderSong] {
        var out: [ProviderSong] = []
        var radios = 0
        while out.count < Self.fmBatchCount && radios < Self.fmMaxRadios {
            let buffered: [ProviderSong] = lock.withLock {
                var picked: [ProviderSong] = []
                while !fmState.queue.isEmpty && (out.count + picked.count) < Self.fmBatchCount {
                    let song = fmState.queue.removeFirst()
                    let tid = song.spotify?.trackID ?? String(song.id)
                    if fmState.gone.insert(tid).inserted {
                        picked.append(song)
                    }
                }
                return picked
            }
            out.append(contentsOf: buffered)
            if out.count >= Self.fmBatchCount { break }

            let seeds = (try? await likedSeeds()) ?? []
            var remaining = lock.withLock { seeds.filter { !fmState.asked.contains($0.spotify?.trackID ?? "") } }
            if remaining.isEmpty && !seeds.isEmpty {
                lock.withLock { fmState.asked.removeAll(); fmState.gone.removeAll() }
                remaining = seeds
            }
            if let seed = remaining.randomElement(), let tid = seed.spotify?.trackID {
                radios += 1
                let fetched = (try? await radioSongs(for: tid)) ?? []
                lock.withLock {
                    fmState.asked.insert(tid)
                    fmState.queue = fetched
                }
            } else {
                break
            }
        }
        // 兜底：若用户暂无点赞歌曲或 inspiredby-mix 接口无返回，从 Spotify「为你打造 / 推荐歌单」随机抽取曲目供私人漫游播放。
        if out.isEmpty {
            let candidates = (try? await getRecommendedPlaylists(limit: 12)) ?? []
            if let chosen = candidates.shuffled().first(where: { !($0.spotify?.playlistID ?? "").isEmpty }),
               let pid = chosen.spotify?.playlistID,
               let songs = try? await getPlaylistDetail(playlistID: pid).songs,
               !songs.isEmpty {
                let shuffled = songs.shuffled()
                let picked: [ProviderSong] = lock.withLock {
                    var result: [ProviderSong] = []
                    for song in shuffled {
                        let tid = song.spotify?.trackID ?? String(song.id)
                        if fmState.gone.insert(tid).inserted {
                            if result.count < 10 {
                                result.append(song)
                            } else {
                                fmState.queue.append(song)
                            }
                        }
                    }
                    return result
                }
                out = picked.isEmpty ? Array(shuffled.prefix(10)) : picked
            }
        }
        return out
    }

    // MARK: - Mutations

    func likeSong(trackID: String, liked: Bool) async throws {
        let uri = try Self.uri(kind: "track", id: trackID)
        try await mutate(liked ? "addToLibrary" : "removeFromLibrary", variables: ["libraryItemUris": [uri]])
        lock.withLock { cachedSeeds = nil }
    }

    func createPlaylist(name: String) async throws -> ProviderPlaylist {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw SpotifyAPIError.invalidName(L("请输入歌单名称")) }
        guard title.count <= Self.maxPlaylistNameLength else {
            throw SpotifyAPIError.invalidName(String(format: L("Spotify 歌单名称最多 %d 个字"), Self.maxPlaylistNameLength))
        }
        guard let url = URL(string: "\(Self.spclientBase)/playlist/v2/playlist?format=json") else {
            throw SpotifyAPIError.refused(L("Spotify 没有创建歌单"))
        }
        let body = try await sendJSON(
            url: url,
            method: "POST",
            jsonBody: ["ops": [["kind": "UPDATE_LIST_ATTRIBUTES", "updateListAttributes": ["newAttributes": ["values": ["name": title]]]]]]
        )
        guard let uri = body?["uri"] as? String,
              let pid = Self.extractID(fromURI: uri, kind: "playlist") else {
            throw SpotifyAPIError.refused(L("Spotify 没有创建歌单"))
        }
        try await mutate("addItemsToRootlist", variables: ["uris": [uri]])
        let numID = PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: pid)
        var pl = ProviderPlaylist(id: numID, name: title, coverURL: nil, trackCount: 0, source: .spotify)
        pl.spotify = SpotifyPlaylistReference(playlistID: pid, description: nil, isLiked: false)
        pl.isOwned = true
        return pl
    }

    func updatePlaylistTracks(playlistID: String, isLiked: Bool, trackIDs: [String], adding: Bool) async throws {
        let uniqueURIs = Array(NSOrderedSet(array: try trackIDs.map { try Self.uri(kind: "track", id: $0) })) as? [String] ?? []
        guard !uniqueURIs.isEmpty else { return }
        if isLiked || playlistID == Self.likedPlaylistID {
            for uri in uniqueURIs {
                try await mutate(adding ? "addToLibrary" : "removeFromLibrary", variables: ["libraryItemUris": [uri]])
            }
            lock.withLock { cachedSeeds = nil }
            return
        }
        let (head, rows) = try await readAllPlaylistRows(id: playlistID, whole: true)
        let canEdit = ((head["currentUserCapabilities"] as? [String: Any])?["canEditItems"] as? Bool) ?? false
        guard canEdit else {
            throw SpotifyAPIError.readOnly(L("这个歌单不是你创建的，不能修改"))
        }
        var held: [String: [String]] = [:]
        for row in rows {
            if let uri = ((row["itemV2"] as? [String: Any])?["data"] as? [String: Any])?["uri"] as? String, !uri.isEmpty {
                let uid = (row["uid"] as? String) ?? ""
                held[uri, default: []].append(uid)
            }
        }
        let playlistURI = try Self.uri(kind: "playlist", id: playlistID)
        let work: [String] = adding
            ? uniqueURIs.filter { held[$0] == nil }
            : uniqueURIs.flatMap { held[$0] ?? [] }.filter { !$0.isEmpty }
        var idx = 0
        while idx < work.count {
            let chunk = Array(work[idx..<min(idx + Self.songsPerChange, work.count)])
            if adding {
                try await mutate("addToPlaylist", variables: [
                    "playlistItemUris": chunk,
                    "playlistUri": playlistURI,
                    "newPosition": ["moveType": "BOTTOM_OF_PLAYLIST", "fromUid": NSNull()],
                ])
            } else {
                try await mutate("removeFromPlaylist", variables: [
                    "playlistUri": playlistURI,
                    "uids": chunk,
                ])
            }
            idx += Self.songsPerChange
        }
    }

    func subscribePlaylist(playlistID: String, subscribed: Bool) async throws {
        if playlistID == Self.likedPlaylistID {
            throw SpotifyAPIError.readOnly(L("这是你自己的歌单"))
        }
        let head = try await readPlaylistPage(id: playlistID, offset: 0, limit: 1)
        let owner = ((head["ownerV2"] as? [String: Any])?["data"] as? [String: Any])?["username"] as? String ?? ""
        let canAdmin = ((head["currentUserCapabilities"] as? [String: Any])?["canAdministratePermissions"] as? Bool) ?? false
        let currentUID = lock.withLock { activeCredentials?["userid"] } ?? ""
        if canAdmin || (!owner.isEmpty && String(SpotifyAuthHelper.sha256Hex("coda-spotify:\(owner)").prefix(24)) == currentUID) {
            throw SpotifyAPIError.readOnly(L("这是你自己的歌单"))
        }
        let uri = try Self.uri(kind: "playlist", id: playlistID)
        try await mutate(subscribed ? "addItemsToRootlist" : "removeItemsFromRootlist", variables: ["uris": [uri]])
    }

    func subscribeAlbum(albumID: String, saved: Bool) async throws {
        let uri = try Self.uri(kind: "album", id: albumID)
        try await mutate(saved ? "addToLibrary" : "removeFromLibrary", variables: ["libraryItemUris": [uri]])
    }
}
