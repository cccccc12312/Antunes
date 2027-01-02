import CryptoKit
import Foundation

enum AppleMusicAPIError: LocalizedError {
    case authRequired(String)
    case network(String)
    case rateLimited(String)
    case refused(String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .authRequired(let m), .network(let m), .rateLimited(let m), .refused(let m), .invalidResponse(let m):
            return m
        }
    }

    static func fromHTTP(_ status: Int) -> AppleMusicAPIError {
        switch status {
        case 401: return .authRequired(L("Apple Music 登录已失效，请重新登录"))
        case 403: return .refused(L("Apple Music 拒绝了请求（HTTP 403）"))
        case 429: return .rateLimited(L("Apple Music 请求过于频繁，请稍后再试"))
        default: return .network(String(format: L("Apple Music 请求失败（HTTP %d）"), status))
        }
    }
}

/// Apple Music MusicKit Web API (`amp-api.music.apple.com`) 原生客户端。
/// 提供登录、曲库、歌单、专辑、歌手、搜索、首页/探索推荐、私人漫游、TTML 逐字歌词与收藏/歌单变更；
/// 不提供官方音频流（FairPlay DRM 保护），播放由 Antunes 借源或自定义音源完成。
final class AppleMusicAPI: @unchecked Sendable {
    static let shared = AppleMusicAPI()

    struct Profile: Sendable {
        let userID: String
        let nickname: String
        let avatarURL: String
        let storefront: String
        let signature: String
        let vipBadge: String
        let isSubscribed: Bool?
    }

    struct HomeSection: Sendable {
        let id: String
        let title: String
        let playlists: [ProviderPlaylist]
    }

    struct HomeBundle: Sendable {
        let sections: [HomeSection]
        let playlistSections: [HomeSection]
        let playlists: [ProviderPlaylist]
        let songs: [ProviderSong]
        let albums: [ProviderAlbum]
    }

    struct SearchBundle: Sendable {
        let songs: [ProviderSong]
        let albums: [ProviderAlbum]
        let playlists: [ProviderPlaylist]
        let artists: [ProviderArtist]
    }

    private let lock = NSLock()
    private var activeCredentials: [String: String] = [:]
    private var storefrontCache: [String: String] = [:]
    private var edgeDownUntil: Date = .distantPast
    private var devTokenOverride: String?

    private init() {}

    func restore(_ credentials: [String: String]) {
        lock.withLock {
            activeCredentials = credentials
        }
    }

    func logout() {
        lock.withLock {
            activeCredentials.removeAll()
            storefrontCache.removeAll()
            edgeDownUntil = .distantPast
        }
    }

    func clearCache() {
        lock.withLock {
            storefrontCache.removeAll()
        }
    }

    private func currentCredentials(_ override: [String: String]? = nil) -> [String: String] {
        if let override, !override.isEmpty { return override }
        return lock.withLock { activeCredentials }
    }

    // MARK: - Core HTTP

    private func authToken(from credentials: [String: String]) -> String {
        if let token = credentials["token"], !token.isEmpty { return token }
        if let cookie = credentials["cookie"], !cookie.isEmpty {
            return AppleMusicAuthHelper.tokenFromCookieHeader(cookie)
        }
        return ""
    }

    private func devToken(from credentials: [String: String]) -> String {
        if let override = lock.withLock({ devTokenOverride }), !override.isEmpty {
            return override
        }
        if let d = credentials["dev"], AppleMusicAuthHelper.devTokenUsable(d) {
            return d
        }
        return AppleMusicAuthHelper.currentDevToken()
    }

    private func requestJSON(
        path: String,
        method: String = "GET",
        query: [String: String] = [:],
        body: Any? = nil,
        credentials: [String: String]? = nil,
        useEdge: Bool = false,
        allowDevRefresh: Bool = true
    ) async throws -> [String: Any] {
        let creds = currentCredentials(credentials)
        let base = useEdge ? AppleMusicAuthConfig.edgeBaseURL : AppleMusicAuthConfig.baseURL
        let fullURLString = path.hasPrefix("http") ? path : (base + path)
        guard var comp = URLComponents(string: fullURLString) else {
            throw AppleMusicAPIError.invalidResponse(L("Apple Music 请求地址无效"))
        }
        if !query.isEmpty {
            var items = comp.queryItems ?? []
            for (k, v) in query {
                items.append(URLQueryItem(name: k, value: v))
            }
            comp.queryItems = items
        }
        guard let url = comp.url else {
            throw AppleMusicAPIError.invalidResponse(L("Apple Music 请求地址无效"))
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 18
        req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
        req.setValue(AppleMusicAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(devToken(from: creds))", forHTTPHeaderField: "Authorization")

        let userToken = authToken(from: creds)
        if !userToken.isEmpty {
            req.setValue(userToken, forHTTPHeaderField: "Music-User-Token")
        }
        if let cookie = creds["cookie"], !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let status: Int
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            data = d
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            throw AppleMusicAPIError.network(L("Apple Music 网络请求失败，请检查网络或代理"))
        }

        if status == 401 && allowDevRefresh {
            let refreshed = await AppleMusicAuthHelper.refreshDevToken(force: true)
            if !refreshed.isEmpty {
                lock.withLock { devTokenOverride = refreshed }
                return try await requestJSON(
                    path: path,
                    method: method,
                    query: query,
                    body: body,
                    credentials: creds,
                    useEdge: useEdge,
                    allowDevRefresh: false
                )
            }
        }

        if status == 429 && !useEdge && path.hasPrefix("/v1/catalog/") {
            let canEdge = lock.withLock { Date() >= edgeDownUntil }
            if canEdge {
                do {
                    return try await requestJSON(
                        path: path,
                        method: method,
                        query: query,
                        body: body,
                        credentials: creds,
                        useEdge: true,
                        allowDevRefresh: allowDevRefresh
                    )
                } catch {
                    lock.withLock { edgeDownUntil = Date().addingTimeInterval(60) }
                }
            }
        }

        if status == 204 || data.isEmpty {
            if (200..<300).contains(status) { return [:] }
            throw AppleMusicAPIError.fromHTTP(status)
        }
        guard (200..<300).contains(status) else {
            throw AppleMusicAPIError.fromHTTP(status)
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return [:]
    }

    // MARK: - Profile & Storefront

    func storefront(credentials: [String: String]? = nil) async -> String {
        let creds = currentCredentials(credentials)
        let userToken = authToken(from: creds)
        let cacheKey = String(userToken.prefix(24))
        if !cacheKey.isEmpty, let cached = lock.withLock({ storefrontCache[cacheKey] }), !cached.isEmpty {
            return cached
        }
        if let saved = creds["storefront"], !saved.isEmpty {
            if !cacheKey.isEmpty { lock.withLock { storefrontCache[cacheKey] = saved } }
            return saved
        }
        if !userToken.isEmpty,
           let json = try? await requestJSON(path: "/v1/me/storefront", credentials: creds),
           let first = (json["data"] as? [[String: Any]])?.first,
           let id = first["id"] as? String, !id.isEmpty {
            let sf = id.lowercased()
            if !cacheKey.isEmpty { lock.withLock { storefrontCache[cacheKey] = sf } }
            return sf
        }
        return "cn"
    }

    func refreshedProfile(credentials: [String: String]) async -> (status: MusicAccountValidity, nickname: String?, avatarURL: String?, isVIP: Bool?, updatedCredentials: [String: String]?) {
        let token = authToken(from: credentials)
        guard !token.isEmpty else { return (.invalid, nil, nil, nil, nil) }
        do {
            let profile = try await readProfile(credentials: credentials)
            var updated = credentials
            updated["userid"] = profile.userID
            updated["storefront"] = profile.storefront
            updated["nickname"] = profile.nickname
            updated["avatar"] = profile.avatarURL
            updated["signature"] = profile.signature
            updated["vipBadge"] = profile.vipBadge
            return (.valid, profile.nickname, profile.avatarURL, profile.isSubscribed, updated)
        } catch let err as AppleMusicAPIError {
            if case .authRequired = err { return (.invalid, nil, nil, nil, nil) }
            return (.unknown, nil, nil, nil, nil)
        } catch {
            return (.unknown, nil, nil, nil, nil)
        }
    }

    func readProfile(credentials: [String: String]) async throws -> Profile {
        let token = authToken(from: credentials)
        guard !token.isEmpty else {
            throw AppleMusicAPIError.authRequired(L("缺少 Apple Music 会话凭证，请重新登录"))
        }

        async let sfTask = requestJSON(path: "/v1/me/storefront", credentials: credentials)
        async let accTask = try? requestJSON(path: "/v1/me/account", credentials: credentials)
        async let socTask = try? requestJSON(path: "/v1/me/social/profile", credentials: credentials)
        async let grayAccTask = fetchICloudAccountInfo(credentials: credentials)
        async let memberTask = detectMembership(credentials: credentials)

        let sfJson = try await sfTask
        let accountJson = await accTask
        let socialJson = await socTask
        let grayAcc = await grayAccTask
        let memberInfo = await memberTask

        let sfFirst = (sfJson["data"] as? [[String: Any]])?.first
        let sfID = ((sfFirst?["id"] as? String) ?? "cn").lowercased()
        let sfName = ((sfFirst?["attributes"] as? [String: Any])?["name"] as? String) ?? ""

        let accFirst = (accountJson?["data"] as? [[String: Any]])?.first
        let accAttr = (accFirst?["attributes"] as? [String: Any]) ?? [:]
        let socFirst = (socialJson?["data"] as? [[String: Any]])?.first
        let socAttr = (socFirst?["attributes"] as? [String: Any]) ?? [:]

        // 优先使用 iCloud / Apple ID 真实昵称，其次社交资料，最后回退区服名
        let nickname = [
            grayAcc.nickname,
            accAttr["name"] as? String,
            accAttr["displayName"] as? String,
            accAttr["nickname"] as? String,
            socAttr["displayName"] as? String,
            socAttr["name"] as? String,
            socAttr["handle"] as? String,
            sfName.isEmpty ? nil : sfName,
            "Apple Music",
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? "Apple Music"

        var avatar = [
            grayAcc.avatarURL,
            artworkURL(from: accAttr["avatarArtwork"]),
            artworkURL(from: accAttr["artwork"]),
            artworkURL(from: socAttr["avatarArtwork"]),
            artworkURL(from: socAttr["artwork"]),
            credentials["web_avatar"],
        ].compactMap { $0 }.first(where: { !$0.isEmpty }) ?? ""

        if avatar.isEmpty {
            avatar = await fetchAvatarFromProfilePage(social: socFirst, credentials: credentials)
        }
        if avatar.isEmpty {
            avatar = AppleMusicAuthConfig.fallbackAvatarURL
        }

        let regionTag = AppleMusicAuthHelper.regionLabel(for: sfID)
        let signature: String
        if !regionTag.isEmpty && !memberInfo.label.isEmpty {
            signature = "\(regionTag) · \(memberInfo.label)"
        } else if !regionTag.isEmpty {
            signature = regionTag
        } else {
            signature = memberInfo.label
        }

        let rawID = (accFirst?["id"] as? String)
            ?? (socFirst?["id"] as? String)
            ?? String(token.prefix(40))
        let userID = rawID.isEmpty ? "am-user" : rawID
        lock.withLock { storefrontCache[String(token.prefix(24))] = sfID }

        return Profile(
            userID: userID,
            nickname: nickname,
            avatarURL: avatar,
            storefront: sfID,
            signature: signature,
            vipBadge: memberInfo.vipBadge,
            isSubscribed: memberInfo.isSubscribed
        )
    }

    private func fetchCommerceJSON(urlString: String, credentials: [String: String]) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("https://music.apple.com/", forHTTPHeaderField: "Origin")
        req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(AppleMusicAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("Bearer \(devToken(from: credentials))", forHTTPHeaderField: "Authorization")
        let ut = authToken(from: credentials)
        if !ut.isEmpty { req.setValue(ut, forHTTPHeaderField: "Music-User-Token") }
        if let cookie = credentials["cookie"], !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private func composeICloudName(first: String?, last: String?) -> String? {
        let f = (first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let l = (last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if f.isEmpty && l.isEmpty { return nil }
        if !f.isEmpty && !l.isEmpty {
            let hasCJK = (f + l).unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            return hasCJK ? (l + f) : "\(f) \(l)"
        }
        return f.isEmpty ? l : f
    }

    private func extractAnyAvatar(from dict: [String: Any]) -> String {
        let keys = ["avatarArtwork", "avatar", "artwork", "photoUrl", "avatarUrl", "profileImageUrl", "imageUrl", "photo"]
        for k in keys {
            if let v = dict[k] {
                if let s = v as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.hasPrefix("http") || clean.hasPrefix("//") {
                        return clean.hasPrefix("//") ? ("https:" + clean) : clean
                    }
                }
                let u = artworkURL(from: v, size: 512)
                if !u.isEmpty { return u }
            }
        }
        return ""
    }

    private func fetchICloudAccountInfo(credentials: [String: String]) async -> (nickname: String?, avatarURL: String?) {
        async let webInfoTask = fetchCommerceJSON(urlString: "https://buy.music.apple.com/account/web/info", credentials: credentials)
        async let simpleTask = fetchCommerceJSON(urlString: "https://amp-account.itunes.apple.com/account/v1/simpleProfile/info", credentials: credentials)
        let (webInfo, simpleInfo) = await (webInfoTask, simpleTask)

        var bestName: String?
        var bestAvatar: String?

        if let info = webInfo {
            let name = composeICloudName(first: info["firstName"] as? String, last: info["lastName"] as? String)
                ?? (info["email"] as? String)
            if let name, !name.isEmpty { bestName = name }
            let av = extractAnyAvatar(from: info)
            if !av.isEmpty { bestAvatar = av }
        }
        if let prof = simpleInfo {
            let sponsor = (prof["sponsor"] as? [String: Any])
                ?? ((prof["data"] as? [String: Any])?["sponsor"] as? [String: Any])
            if let sp = sponsor {
                if bestName == nil {
                    let name = composeICloudName(first: sp["firstName"] as? String, last: sp["lastName"] as? String)
                        ?? (sp["appleId"] as? String)
                    if let name, !name.isEmpty { bestName = name }
                }
                if bestAvatar == nil {
                    let av = extractAnyAvatar(from: sp)
                    if !av.isEmpty { bestAvatar = av }
                }
            }
            if bestAvatar == nil {
                let av = extractAnyAvatar(from: prof)
                if !av.isEmpty { bestAvatar = av }
            }
        }
        if bestName == nil || bestAvatar == nil {
            for base in [
                "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountSummary",
                "https://finance-app.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountSummary",
            ] {
                if let json = await fetchCommerceJSON(urlString: base, credentials: credentials),
                   json["errorNumber"] == nil {
                    let attr = (json["attributes"] as? [String: Any])
                        ?? ((json["data"] as? [String: Any])?["attributes"] as? [String: Any])
                        ?? json
                    if bestName == nil {
                        let name = (attr["accountName"] as? String)
                            ?? (attr["displayName"] as? String)
                            ?? (attr["nickname"] as? String)
                            ?? composeICloudName(first: attr["firstName"] as? String, last: attr["lastName"] as? String)
                            ?? (attr["email"] as? String)
                        if let name, !name.isEmpty { bestName = name }
                    }
                    if bestAvatar == nil {
                        let av = extractAnyAvatar(from: attr)
                        if !av.isEmpty { bestAvatar = av }
                    }
                    if bestName != nil && bestAvatar != nil { break }
                }
            }
        }
        return (bestName, bestAvatar)
    }

    private func fetchAvatarFromProfilePage(social: [String: Any]?, credentials: [String: String]) async -> String {
        guard let social else { return "" }
        let attrs = (social["attributes"] as? [String: Any]) ?? [:]
        var candidates: [String] = []
        func push(_ raw: String?) {
            guard var u = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return }
            if u.hasPrefix("//") { u = "https:" + u }
            if !u.hasPrefix("http") {
                if !u.hasPrefix("/") { u = "/" + u }
                u = "https://music.apple.com" + u
            }
            guard u.contains("music.apple.com"), u.contains("/profile/") else { return }
            let clean = u.components(separatedBy: "#").first ?? u
            if !candidates.contains(clean) { candidates.append(clean) }
        }
        push(attrs["url"] as? String)
        push(attrs["href"] as? String)
        push(attrs["shareUrl"] as? String)
        if let handle = attrs["handle"] as? String, !handle.isEmpty {
            push("/profile/\(handle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? handle)")
        }
        if let sid = social["id"] as? String, !sid.isEmpty, !sid.hasPrefix("http"), !sid.hasPrefix("/") {
            push("/profile/\(sid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sid)")
        }

        let patterns = [
            #""avatar"\s*:\s*\{\s*"url"\s*:\s*"([^"]+)""#,
            #""artwork"\s*:\s*\{\s*"url"\s*:\s*"([^"]+)""#,
            #"<meta[^>]+property=["']og:image["'][^>]*content=["']([^"']+)["']"#,
            #"<meta[^>]+content=["']([^"']+)["'][^>]*property=["']og:image["']"#,
        ]
        for pageURL in candidates.prefix(2) {
            guard let url = URL(string: pageURL) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            req.setValue(AppleMusicAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
            if let cookie = credentials["cookie"], !cookie.isEmpty {
                req.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8) else { continue }
            for pat in patterns {
                guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                      match.numberOfRanges > 1,
                      let r = Range(match.range(at: 1), in: html) else { continue }
                var found = String(html[r])
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "\\/", with: "/")
                    .replacingOccurrences(of: "\\u002F", with: "/")
                if found.hasPrefix("//") { found = "https:" + found }
                guard found.hasPrefix("http") else { continue }
                let lower = found.lowercased()
                if lower.contains("apple-music-og") || lower.contains("og-image") || lower.contains("social-profile-default") || lower.contains("defaultartwork") {
                    continue
                }
                return found.replacingOccurrences(of: "{w}", with: "512")
                    .replacingOccurrences(of: "{h}", with: "512")
                    .replacingOccurrences(of: "{f}", with: "jpg")
            }
        }
        return ""
    }

    private func detectMembership(credentials: [String: String]) async -> (isSubscribed: Bool?, label: String, vipBadge: String) {
        for base in [
            "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/getSubscriptionInfoSrv?detail=lite&subscriptionType=music",
            "https://finance-app.itunes.apple.com/WebObjects/MZFinance.woa/wa/getSubscriptionInfoSrv?detail=lite&subscriptionType=music",
        ] {
            if let json = await fetchCommerceJSON(urlString: base, credentials: credentials),
               json["errorNumber"] == nil {
                let sub = (json["subscription"] as? [String: Any])
                    ?? (json["attributes"] as? [String: Any])
                    ?? json
                let subType = ((sub["subscriberType"] as? String) ?? (sub["subscriptionType"] as? String) ?? "").lowercased()
                let active = (sub["active"] as? Bool == true)
                    || (sub["isSubscribed"] as? Bool == true)
                    || ["premium", "family", "voice", "individual", "student"].contains(subType)
                if active {
                    if subType == "family" {
                        return (true, L("Apple Music 家庭会员"), L("Apple Music 会员"))
                    }
                    if subType == "student" {
                        return (true, L("Apple Music 学生会员"), L("Apple Music 会员"))
                    }
                    return (true, L("Apple Music 会员"), L("Apple Music 会员"))
                }
            }
        }

        // 兜底：通过云资料库权限探测会员状态（200 = 已订阅，400/40015 CloudLibrary = 未订阅）
        guard let url = URL(string: "\(AppleMusicAuthConfig.baseURL)/v1/me/library/playlists?limit=1") else {
            return (nil, "", "")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        req.setValue("Bearer \(devToken(from: credentials))", forHTTPHeaderField: "Authorization")
        let ut = authToken(from: credentials)
        if !ut.isEmpty { req.setValue(ut, forHTTPHeaderField: "Music-User-Token") }
        if let cookie = credentials["cookie"], !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse {
            if (200..<300).contains(http.statusCode) {
                return (true, L("Apple Music 会员"), L("Apple Music 会员"))
            }
            if http.statusCode == 400 {
                let body = String(data: data, encoding: .utf8) ?? ""
                if body.contains("40015") || body.localizedCaseInsensitiveContains("CloudLibrary") {
                    return (false, L("未订阅"), "")
                }
            }
        }
        return (nil, "", "")
    }

    // MARK: - Library

    func getLikedSongs(credentials: [String: String]? = nil) async throws -> [ProviderSong] {
        var songs: [ProviderSong] = []
        var offset = 0
        let pageSize = 100
        for _ in 0..<6 {
            let json = try await requestJSON(
                path: "/v1/me/library/songs",
                query: ["limit": "\(pageSize)", "offset": "\(offset)", "include": "catalog"],
                credentials: credentials
            )
            let rows = (json["data"] as? [[String: Any]]) ?? []
            if rows.isEmpty { break }
            songs.append(contentsOf: rows.compactMap { parseSong($0) })
            if rows.count < pageSize || json["next"] == nil { break }
            offset += rows.count
        }
        return songs
    }

    static let likedPlaylistID = "liked"

    private static func isFavoritePlaylistName(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return n == "喜爱歌曲" || n == "喜愛歌曲" || n == "favorite songs" || n == "favourite songs"
            || n == "我喜欢的音乐" || n == "我喜欢"
    }

    func getUserPlaylists(credentials: [String: String]? = nil) async throws -> [ProviderPlaylist] {
        var out: [ProviderPlaylist] = []
        var offset = 0
        let pageSize = 100
        var foundLikedIndex: Int?
        for _ in 0..<4 {
            let json = try await requestJSON(
                path: "/v1/me/library/playlists",
                query: ["limit": "\(pageSize)", "offset": "\(offset)"],
                credentials: credentials
            )
            let rows = (json["data"] as? [[String: Any]]) ?? []
            if rows.isEmpty { break }
            for row in rows {
                guard var pl = parsePlaylist(row) else { continue }
                let attrs = (row["attributes"] as? [String: Any]) ?? [:]
                let canEdit = (attrs["canEdit"] as? Bool) ?? false
                let isFav = Self.isFavoritePlaylistName(pl.name)
                if isFav && foundLikedIndex == nil {
                    foundLikedIndex = out.count
                    if let ref = pl.appleMusic {
                        pl.appleMusic = AppleMusicPlaylistReference(
                            playlistID: ref.playlistID,
                            catalogID: ref.catalogID,
                            description: ref.description,
                            isLiked: true
                        )
                    }
                    pl.isOwned = true
                    pl.isSubscribed = false
                } else {
                    pl.isOwned = canEdit
                    pl.isSubscribed = !canEdit
                }
                out.append(pl)
            }
            if rows.count < pageSize || json["next"] == nil { break }
            offset += rows.count
        }
        if let idx = foundLikedIndex {
            if idx > 0 {
                let fav = out.remove(at: idx)
                out.insert(fav, at: 0)
            }
        } else {
            let firstLiked = (try? await requestJSON(
                path: "/v1/me/library/songs",
                query: ["limit": "1"],
                credentials: credentials
            ))
            let firstRow = (firstLiked?["data"] as? [[String: Any]])?.first
            let coverStr = artworkURL(from: (firstRow?["attributes"] as? [String: Any])?["artwork"])
            let total = ((firstLiked?["meta"] as? [String: Any])?["total"] as? Int) ?? 0
            var likedPl = ProviderPlaylist(
                id: stableID("am:playlist:\(Self.likedPlaylistID)"),
                name: L("我喜欢的音乐"),
                coverURL: coverStr.isEmpty ? nil : URL(string: coverStr),
                trackCount: total,
                source: .appleMusic
            )
            likedPl.isOwned = true
            likedPl.isSubscribed = false
            likedPl.appleMusic = AppleMusicPlaylistReference(
                playlistID: Self.likedPlaylistID,
                catalogID: "",
                description: nil,
                isLiked: true
            )
            out.insert(likedPl, at: 0)
        }
        return out
    }

    func getUserAlbums(credentials: [String: String]? = nil) async throws -> [ProviderAlbum] {
        let json = try await requestJSON(
            path: "/v1/me/library/albums",
            query: ["limit": "100"],
            credentials: credentials
        )
        let rows = (json["data"] as? [[String: Any]]) ?? []
        return rows.compactMap { parseAlbum($0) }
    }

    func getFollowedArtists(credentials: [String: String]? = nil) async throws -> [ProviderArtist] {
        let json = try await requestJSON(
            path: "/v1/me/library/artists",
            query: ["limit": "100", "include": "catalog"],
            credentials: credentials
        )
        let rows = (json["data"] as? [[String: Any]]) ?? []
        return rows.compactMap { parseArtist($0) }
    }

    // MARK: - Catalog & Details

    func getPlaylistDetail(playlistID: String, credentials: [String: String]? = nil) async throws -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        if playlistID == Self.likedPlaylistID {
            let songs = try await getLikedSongs(credentials: credentials)
            var likedPl = ProviderPlaylist(
                id: stableID("am:playlist:\(Self.likedPlaylistID)"),
                name: L("我喜欢的音乐"),
                coverURL: songs.first?.coverURL,
                trackCount: songs.count,
                source: .appleMusic
            )
            likedPl.isOwned = true
            likedPl.appleMusic = AppleMusicPlaylistReference(
                playlistID: Self.likedPlaylistID,
                catalogID: "",
                description: nil,
                isLiked: true
            )
            return (likedPl, songs)
        }
        let sf = await storefront(credentials: credentials)
        let isLib = playlistID.hasPrefix("p.")
        let path = isLib ? "/v1/me/library/playlists/\(playlistID)" : "/v1/catalog/\(sf)/playlists/\(playlistID)"
        let json = try await requestJSON(
            path: path,
            query: ["include": "tracks"],
            credentials: credentials
        )
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            throw AppleMusicAPIError.invalidResponse(L("未能读取该 Apple Music 歌单"))
        }
        let playlist = parsePlaylist(first)
        let tracksRel = ((first["relationships"] as? [String: Any])?["tracks"] as? [String: Any])
        var trackRows = (tracksRel?["data"] as? [[String: Any]]) ?? []
        var nextHref = tracksRel?["next"] as? String
        var pageCount = 0
        while let href = nextHref, !href.isEmpty, pageCount < 5 {
            pageCount += 1
            if let more = try? await requestJSON(path: href, credentials: credentials),
               let moreRows = more["data"] as? [[String: Any]], !moreRows.isEmpty {
                trackRows.append(contentsOf: moreRows)
                nextHref = more["next"] as? String
            } else {
                break
            }
        }
        return (playlist, trackRows.compactMap { parseSong($0) })
    }

    func getAlbumDetail(id: String, credentials: [String: String]? = nil) async throws -> (album: ProviderAlbum?, songs: [ProviderSong], description: String) {
        let sf = await storefront(credentials: credentials)
        let isLib = id.hasPrefix("l.")
        let path = isLib ? "/v1/me/library/albums/\(id)" : "/v1/catalog/\(sf)/albums/\(id)"
        let json = try await requestJSON(
            path: path,
            query: ["include": "tracks"],
            credentials: credentials
        )
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            throw AppleMusicAPIError.invalidResponse(L("未能读取该 Apple Music 专辑"))
        }
        let album = parseAlbum(first)
        let attrs = (first["attributes"] as? [String: Any]) ?? [:]
        let notes = (attrs["editorialNotes"] as? [String: Any]) ?? [:]
        let desc = (notes["standard"] as? String) ?? (notes["short"] as? String) ?? ""
        let trackRows = (((first["relationships"] as? [String: Any])?["tracks"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        return (album, trackRows.compactMap { parseSong($0, fallbackAlbumName: album?.name, fallbackCover: album?.coverURL) }, desc)
    }

    func getArtistDetail(id: String, credentials: [String: String]? = nil) async throws -> (artist: ProviderArtist?, songs: [ProviderSong], albums: [ProviderAlbum], description: String) {
        let sf = await storefront(credentials: credentials)
        let catalogID: String
        if id.hasPrefix("r.") {
            let lib = try await requestJSON(
                path: "/v1/me/library/artists/\(id)",
                query: ["include": "catalog"],
                credentials: credentials
            )
            let first = (lib["data"] as? [[String: Any]])?.first
            let catFirst = (((first?["relationships"] as? [String: Any])?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
            catalogID = (catFirst?["id"] as? String) ?? id
        } else {
            catalogID = id
        }

        let json = try await requestJSON(
            path: "/v1/catalog/\(sf)/artists/\(catalogID)",
            query: ["views": "top-songs,featured-albums,full-albums,singles"],
            credentials: credentials
        )
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            throw AppleMusicAPIError.invalidResponse(L("未能读取该 Apple Music 歌手"))
        }
        let artist = parseArtist(first)
        let attrs = (first["attributes"] as? [String: Any]) ?? [:]
        let notes = (attrs["editorialNotes"] as? [String: Any]) ?? [:]
        let brief = (notes["standard"] as? String) ?? (notes["short"] as? String) ?? ""
        let views = (first["views"] as? [String: Any]) ?? [:]
        let topSongRows = ((views["top-songs"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let songs = topSongRows.compactMap { parseSong($0) }

        var albums: [ProviderAlbum] = []
        var seen = Set<String>()
        for key in ["featured-albums", "full-albums", "singles"] {
            let rows = ((views[key] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
            for row in rows {
                if let alb = parseAlbum(row), seen.insert(alb.id).inserted {
                    albums.append(alb)
                }
            }
        }
        return (artist, songs, albums, brief)
    }

    // MARK: - Search

    func search(keyword: String, limit: Int = 25, offset: Int = 0, credentials: [String: String]? = nil) async throws -> SearchBundle {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SearchBundle(songs: [], albums: [], playlists: [], artists: [])
        }
        let sf = await storefront(credentials: credentials)
        let capped = max(1, min(limit, 25))
        let json = try await requestJSON(
            path: "/v1/catalog/\(sf)/search",
            query: [
                "term": trimmed,
                "types": "songs,albums,playlists,artists",
                "limit": "\(capped)",
                "offset": "\(max(0, offset))",
            ],
            credentials: credentials
        )
        let results = (json["results"] as? [String: Any]) ?? [:]
        let songRows = ((results["songs"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let albumRows = ((results["albums"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let playlistRows = ((results["playlists"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let artistRows = ((results["artists"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        return SearchBundle(
            songs: songRows.compactMap { parseSong($0) },
            albums: albumRows.compactMap { parseAlbum($0) },
            playlists: playlistRows.compactMap { parsePlaylist($0) },
            artists: artistRows.compactMap { parseArtist($0) }
        )
    }

    // MARK: - Home / Explore / Daily / Personal FM

    func getHomeDiscovery(credentials: [String: String]? = nil) async throws -> HomeBundle {
        let sf = await storefront(credentials: credentials)
        async let recsTask = try? requestJSON(path: "/v1/me/recommendations", credentials: credentials)
        async let chartsTask = try? requestJSON(
            path: "/v1/catalog/\(sf)/charts",
            query: ["types": "songs,albums,playlists", "limit": "24"],
            credentials: credentials
        )
        let (recsJson, chartsJson) = await (recsTask, chartsTask)

        var sections: [HomeSection] = []
        var seenPlaylists = Set<String>()
        var extraAlbums: [ProviderAlbum] = []
        var seenAlbums = Set<String>()

        if let groups = recsJson?["data"] as? [[String: Any]] {
            for (idx, group) in groups.enumerated() {
                let attrs = (group["attributes"] as? [String: Any]) ?? [:]
                let titleObj = (attrs["title"] as? [String: Any]) ?? [:]
                let title = (titleObj["stringForDisplay"] as? String)
                    ?? (attrs["reason"] as? [String: Any])?["stringForDisplay"] as? String
                    ?? L("为你推荐")
                let rels = (group["relationships"] as? [String: Any]) ?? [:]
                var items: [[String: Any]] = []
                for relKey in ["contents", "playlists"] {
                    guard let rel = rels[relKey] as? [String: Any] else { continue }
                    let direct = (rel["data"] as? [[String: Any]]) ?? []
                    if !direct.isEmpty {
                        items.append(contentsOf: direct)
                    } else if let href = rel["href"] as? String, !href.isEmpty,
                              let detail = try? await requestJSON(path: href, credentials: credentials),
                              let more = detail["data"] as? [[String: Any]] {
                        items.append(contentsOf: more)
                    }
                }
                var groupPlaylists: [ProviderPlaylist] = []
                for item in items {
                    let type = (item["type"] as? String) ?? ""
                    if type == "playlists" || type == "library-playlists" {
                        if let pl = parsePlaylist(item) {
                            let pid = pl.appleMusic?.playlistID ?? "\(pl.id)"
                            if seenPlaylists.insert(pid).inserted {
                                groupPlaylists.append(pl)
                            }
                        }
                    } else if type == "albums" || type == "library-albums" {
                        if let alb = parseAlbum(item), seenAlbums.insert(alb.id).inserted {
                            extraAlbums.append(alb)
                        }
                    }
                }
                if !groupPlaylists.isEmpty {
                    let sid = (group["id"] as? String) ?? "am-rec-\(idx)"
                    if groupPlaylists.count > 10 {
                        let split = splitPlaylistsByCategory(groupPlaylists, fallbackTitle: title)
                        sections.append(contentsOf: split.enumerated().map { subIdx, s in
                            HomeSection(id: "\(sid)-\(subIdx)", title: s.title, playlists: s.playlists)
                        })
                    } else {
                        sections.append(HomeSection(id: sid, title: title, playlists: groupPlaylists))
                    }
                }
            }
        }

        let results = (chartsJson?["results"] as? [String: Any]) ?? [:]
        var playlistSections: [HomeSection] = []
        var chartPlaylists: [ProviderPlaylist] = []
        if let plGroups = results["playlists"] as? [[String: Any]] {
            for (gIdx, g) in plGroups.enumerated() {
                let groupName = ((g["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var groupList: [ProviderPlaylist] = []
                for row in (g["data"] as? [[String: Any]]) ?? [] {
                    if let pl = parsePlaylist(row) {
                        let pid = pl.appleMusic?.playlistID ?? "\(pl.id)"
                        if seenPlaylists.insert(pid).inserted {
                            groupList.append(pl)
                            chartPlaylists.append(pl)
                        }
                    }
                }
                if !groupList.isEmpty {
                    // 若单个榜单组内包含多类策划人/歌单（超过 10 张），按类型/策划人拆分成多行避免挤在一行
                    if groupList.count > 10 {
                        let split = splitPlaylistsByCategory(groupList, fallbackTitle: groupName.isEmpty ? L("热门歌单") : groupName)
                        playlistSections.append(contentsOf: split)
                    } else {
                        playlistSections.append(HomeSection(
                            id: "am-chart-\(gIdx)",
                            title: groupName.isEmpty ? L("热门歌单") : groupName,
                            playlists: groupList
                        ))
                    }
                }
            }
        }

        // 并发抓取各曲风的热门歌单，按曲风分行展示
        let genreShelves = await fetchGenrePlaylistShelves(storefront: sf, credentials: credentials, excluding: &seenPlaylists)
        playlistSections.append(contentsOf: genreShelves)

        var chartSongs: [ProviderSong] = []
        var seenSongs = Set<String>()
        if let songGroups = results["songs"] as? [[String: Any]] {
            for g in songGroups {
                for row in (g["data"] as? [[String: Any]]) ?? [] {
                    if let s = parseSong(row), seenSongs.insert(s.identityKey).inserted {
                        chartSongs.append(s)
                    }
                }
            }
        }
        if let albGroups = results["albums"] as? [[String: Any]] {
            for g in albGroups {
                for row in (g["data"] as? [[String: Any]]) ?? [] {
                    if let alb = parseAlbum(row), seenAlbums.insert(alb.id).inserted {
                        extraAlbums.append(alb)
                    }
                }
            }
        }

        return HomeBundle(
            sections: sections,
            playlistSections: playlistSections,
            playlists: chartPlaylists,
            songs: chartSongs,
            albums: extraAlbums
        )
    }

    private func splitPlaylistsByCategory(_ playlists: [ProviderPlaylist], fallbackTitle: String) -> [HomeSection] {
        var top100: [ProviderPlaylist] = []
        var city: [ProviderPlaylist] = []
        var curated: [ProviderPlaylist] = []
        for pl in playlists {
            let lower = pl.name.lowercased()
            if lower.contains("top 100") || lower.contains("top100") || pl.name.contains("前 100") || pl.name.contains("百大") {
                top100.append(pl)
            } else if lower.contains("top 25") || pl.name.contains("前 25") || pl.name.contains("城市") {
                city.append(pl)
            } else {
                curated.append(pl)
            }
        }
        var out: [HomeSection] = []
        if !top100.isEmpty { out.append(HomeSection(id: "am-cat-top100", title: L("每日 Top 100"), playlists: top100)) }
        if !city.isEmpty { out.append(HomeSection(id: "am-cat-city", title: L("城市排行榜"), playlists: city)) }
        if !curated.isEmpty { out.append(HomeSection(id: "am-cat-curated", title: fallbackTitle, playlists: curated)) }
        return out
    }

    private func fetchGenrePlaylistShelves(storefront sf: String, credentials: [String: String]?, excluding seen: inout Set<String>) async -> [HomeSection] {
        guard let genresJson = try? await requestJSON(
            path: "/v1/catalog/\(sf)/genres",
            query: ["limit": "24"],
            credentials: credentials
        ), let rows = genresJson["data"] as? [[String: Any]] else {
            return []
        }
        let picked: [(id: String, name: String)] = rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let name = (row["attributes"] as? [String: Any])?["name"] as? String, !name.isEmpty else { return nil }
            return (id, name)
        }.prefix(8).map { $0 }
        guard !picked.isEmpty else { return [] }

        let fetched: [(id: String, name: String, playlists: [ProviderPlaylist])] = await withTaskGroup(of: (String, String, [ProviderPlaylist])?.self) { group in
            for g in picked {
                group.addTask { [self] in
                    guard let json = try? await self.requestJSON(
                        path: "/v1/catalog/\(sf)/charts",
                        query: ["types": "playlists", "limit": "12", "genre": g.id],
                        credentials: credentials
                    ), let results = json["results"] as? [String: Any],
                       let plGroups = results["playlists"] as? [[String: Any]] else {
                        return nil
                    }
                    var list: [ProviderPlaylist] = []
                    for pg in plGroups {
                        for item in (pg["data"] as? [[String: Any]]) ?? [] {
                            if let pl = self.parsePlaylist(item) { list.append(pl) }
                        }
                    }
                    return list.isEmpty ? nil : (g.id, g.name, list)
                }
            }
            var res: [(String, String, [ProviderPlaylist])] = []
            for await item in group {
                if let item { res.append(item) }
            }
            return res
        }

        let order = Dictionary(uniqueKeysWithValues: picked.enumerated().map { ($0.element.id, $0.offset) })
        let sorted = fetched.sorted { (order[$0.id] ?? 99) < (order[$1.id] ?? 99) }
        var shelves: [HomeSection] = []
        for entry in sorted {
            let unique = entry.playlists.filter { pl in
                let pid = pl.appleMusic?.playlistID ?? "\(pl.id)"
                return seen.insert(pid).inserted
            }
            if !unique.isEmpty {
                shelves.append(HomeSection(id: "am-genre-\(entry.id)", title: "\(entry.name) · \(L("热门歌单"))", playlists: unique))
            }
        }
        return shelves
    }

    func getDailySongs(credentials: [String: String]? = nil) async throws -> [ProviderSong] {
        var result: [ProviderSong] = []
        var seen = Set<String>()
        if let recent = try? await requestJSON(
            path: "/v1/me/recent/played/tracks",
            query: ["limit": "30"],
            credentials: credentials
        ), let rows = recent["data"] as? [[String: Any]] {
            for row in rows {
                if let s = parseSong(row), seen.insert(s.identityKey).inserted {
                    result.append(s)
                }
            }
        }
        if result.count < 20 {
            let sf = await storefront(credentials: credentials)
            if let charts = try? await requestJSON(
                path: "/v1/catalog/\(sf)/charts",
                query: ["types": "songs", "limit": "30"],
                credentials: credentials
            ), let results = charts["results"] as? [String: Any],
               let songGroups = results["songs"] as? [[String: Any]] {
                for g in songGroups {
                    for row in (g["data"] as? [[String: Any]]) ?? [] {
                        if let s = parseSong(row), seen.insert(s.identityKey).inserted {
                            result.append(s)
                        }
                    }
                }
            }
        }
        return result
    }

    func getPersonalFM(credentials: [String: String]? = nil) async throws -> [ProviderSong] {
        var pool: [ProviderSong] = []
        var seen = Set<String>()

        // 1) 优先从账号个性化推荐歌单（/v1/me/recommendations）随机抽 2 张歌单的曲目，贴合真实听歌品味
        if let recsJson = try? await requestJSON(path: "/v1/me/recommendations", credentials: credentials),
           let groups = recsJson["data"] as? [[String: Any]] {
            var candidatePlaylists: [String] = []
            for group in groups {
                let rels = (group["relationships"] as? [String: Any]) ?? [:]
                let items = ((rels["contents"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
                for item in items {
                    let type = (item["type"] as? String) ?? ""
                    if (type == "playlists" || type == "library-playlists"),
                       let pid = item["id"] as? String, !pid.isEmpty {
                        candidatePlaylists.append(pid)
                    }
                }
            }
            for pid in candidatePlaylists.shuffled().prefix(2) {
                if let detail = try? await getPlaylistDetail(playlistID: pid, credentials: credentials) {
                    for s in detail.songs.shuffled().prefix(12) where seen.insert(s.identityKey).inserted {
                        pool.append(s)
                    }
                }
            }
        }

        // 2) 补充近期播放与个人资料库歌曲
        if pool.count < 15,
           let recent = try? await requestJSON(path: "/v1/me/recent/played/tracks", query: ["limit": "20"], credentials: credentials),
           let rows = recent["data"] as? [[String: Any]] {
            for row in rows {
                if let s = parseSong(row), seen.insert(s.identityKey).inserted {
                    pool.append(s)
                }
            }
        }
        if pool.count < 15, let liked = try? await getLikedSongs(credentials: credentials) {
            for s in liked.shuffled().prefix(25) where seen.insert(s.identityKey).inserted {
                pool.append(s)
            }
        }
        // 3) 仅当账号完全没有个性化推荐和资料库数据时，才兜底区服热门曲目
        if pool.isEmpty {
            pool = try await getDailySongs(credentials: credentials)
        }
        return pool.shuffled()
    }

    // MARK: - Lyrics (TTML -> LRC + YRC)

    func getLyrics(rawID: String, catalogID: String, credentials: [String: String]? = nil) async throws -> (lrc: String, yrc: String) {
        let sf = await storefront(credentials: credentials)
        var resolvedID = catalogID.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedID.isEmpty {
            let cleanRaw = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanRaw.hasPrefix("i.") {
                if let lib = try? await requestJSON(
                    path: "/v1/me/library/songs/\(cleanRaw)",
                    query: ["include": "catalog"],
                    credentials: credentials
                ), let first = (lib["data"] as? [[String: Any]])?.first {
                    let playParams = ((first["attributes"] as? [String: Any])?["playParams"] as? [String: Any]) ?? [:]
                    let catRel = (((first["relationships"] as? [String: Any])?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
                    resolvedID = (playParams["catalogId"] as? String) ?? (catRel?["id"] as? String) ?? ""
                }
            } else {
                resolvedID = cleanRaw
            }
        }
        guard !resolvedID.isEmpty else { return ("", "") }

        for endpoint in ["syllable-lyrics", "lyrics"] {
            if let json = try? await requestJSON(
                path: "/v1/catalog/\(sf)/songs/\(resolvedID)/\(endpoint)",
                query: ["extend": "ttmlLocalizations"],
                credentials: credentials
            ), let first = (json["data"] as? [[String: Any]])?.first,
               let attrs = first["attributes"] as? [String: Any],
               let ttml = attrs["ttml"] as? String, !ttml.isEmpty {
                let parsed = parseTTML(ttml)
                if !parsed.lrc.isEmpty {
                    return parsed
                }
            }
        }
        return ("", "")
    }

    // MARK: - Mutations

    func likeSong(catalogID: String, liked: Bool, credentials: [String: String]? = nil) async throws {
        guard !catalogID.isEmpty else { return }
        if liked {
            _ = try? await requestJSON(
                path: "/v1/me/favorites",
                method: "POST",
                query: ["ids[songs]": catalogID],
                credentials: credentials
            )
            _ = try? await requestJSON(
                path: "/v1/me/ratings/songs/\(catalogID)",
                method: "PUT",
                body: ["type": "rating", "attributes": ["value": 1]],
                credentials: credentials
            )
        } else {
            _ = try? await requestJSON(
                path: "/v1/me/favorites",
                method: "DELETE",
                query: ["ids[songs]": catalogID],
                credentials: credentials
            )
            _ = try? await requestJSON(
                path: "/v1/me/ratings/songs/\(catalogID)",
                method: "DELETE",
                credentials: credentials
            )
        }
    }

    func createPlaylist(name: String, credentials: [String: String]? = nil) async throws -> ProviderPlaylist {
        let json = try await requestJSON(
            path: "/v1/me/library/playlists",
            method: "POST",
            body: ["attributes": ["name": name]],
            credentials: credentials
        )
        if let first = (json["data"] as? [[String: Any]])?.first,
           var pl = parsePlaylist(first) {
            pl.isOwned = true
            return pl
        }
        var pl = ProviderPlaylist(id: stableID("am:playlist:\(name)"), name: name, coverURL: nil, trackCount: 0, source: .appleMusic)
        pl.isOwned = true
        return pl
    }

    func addTracksToPlaylist(playlistID: String, catalogIDs: [String], credentials: [String: String]? = nil) async throws {
        let data = catalogIDs.filter { !$0.isEmpty }.map { ["id": $0, "type": "songs"] }
        guard !data.isEmpty else { return }
        _ = try await requestJSON(
            path: "/v1/me/library/playlists/\(playlistID)/tracks",
            method: "POST",
            body: ["data": data],
            credentials: credentials
        )
    }

    func subscribePlaylist(catalogID: String, subscribe: Bool, credentials: [String: String]? = nil) async throws {
        guard !catalogID.isEmpty else { return }
        if subscribe {
            _ = try await requestJSON(
                path: "/v1/me/library",
                method: "POST",
                query: ["ids[playlists]": catalogID],
                credentials: credentials
            )
        } else {
            _ = try? await requestJSON(
                path: "/v1/me/favorites",
                method: "DELETE",
                query: ["ids[playlists]": catalogID],
                credentials: credentials
            )
        }
    }

    func subscribeAlbum(catalogID: String, subscribe: Bool, credentials: [String: String]? = nil) async throws {
        guard !catalogID.isEmpty else { return }
        if subscribe {
            _ = try await requestJSON(
                path: "/v1/me/library",
                method: "POST",
                query: ["ids[albums]": catalogID],
                credentials: credentials
            )
        } else {
            _ = try? await requestJSON(
                path: "/v1/me/favorites",
                method: "DELETE",
                query: ["ids[albums]": catalogID],
                credentials: credentials
            )
        }
    }

    // MARK: - Parsers

    func stableID(_ key: String) -> Int {
        let digest = SHA256.hash(data: Data(key.utf8))
        var value: UInt64 = 0
        for byte in digest.prefix(8) { value = (value << 8) | UInt64(byte) }
        return Int(value & 0x3FFF_FFFF) + 7_000_000_000
    }

    private func artworkURL(from value: Any?, size: Int = 600) -> String {
        guard let dict = value as? [String: Any],
              var raw = dict["url"] as? String, !raw.isEmpty else { return "" }
        raw = raw.replacingOccurrences(of: "{w}", with: "\(size)")
            .replacingOccurrences(of: "{h}", with: "\(size)")
            .replacingOccurrences(of: "{f}", with: "jpg")
        if raw.hasPrefix("//") { raw = "https:" + raw }
        return raw
    }

    private func parseSong(_ dict: [String: Any], fallbackAlbumName: String? = nil, fallbackCover: URL? = nil) -> ProviderSong? {
        guard let rawID = dict["id"] as? String, !rawID.isEmpty,
              let attrs = dict["attributes"] as? [String: Any],
              let name = attrs["name"] as? String, !name.isEmpty else { return nil }
        let playParams = (attrs["playParams"] as? [String: Any]) ?? [:]
        let catRel = (((dict["relationships"] as? [String: Any])?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let catalogID = (playParams["catalogId"] as? String)
            ?? (catRel?["id"] as? String)
            ?? (rawID.hasPrefix("i.") ? "" : rawID)
        let primaryID = catalogID.isEmpty ? rawID : catalogID

        let artistName = (attrs["artistName"] as? String) ?? ""
        var artistRefs: [ProviderArtist] = []
        if let artistRel = (((dict["relationships"] as? [String: Any])?["artists"] as? [String: Any])?["data"] as? [[String: Any]]),
           !artistRel.isEmpty {
            artistRefs = artistRel.compactMap { parseArtist($0) }
        }
        let albumRel = (((dict["relationships"] as? [String: Any])?["albums"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let albumID = albumRel?["id"] as? String

        let coverStr = artworkURL(from: attrs["artwork"])
        let coverURL = coverStr.isEmpty ? fallbackCover : URL(string: coverStr)
        let albumName = (attrs["albumName"] as? String) ?? fallbackAlbumName ?? ""
        let durationMS = (attrs["durationInMillis"] as? Double) ?? Double(attrs["durationInMillis"] as? Int ?? 0)

        return ProviderSong(
            id: stableID("am:song:\(primaryID)"),
            name: name,
            artists: artistName,
            album: albumName,
            coverURL: coverURL,
            duration: durationMS / 1000.0,
            source: .appleMusic,
            appleMusic: AppleMusicTrackReference(
                rawID: rawID,
                catalogID: catalogID,
                albumID: albumID,
                artists: artistRefs.isEmpty ? nil : artistRefs
            ),
            fee: 0
        )
    }

    private func parsePlaylist(_ dict: [String: Any]) -> ProviderPlaylist? {
        guard let rawID = dict["id"] as? String, !rawID.isEmpty,
              let attrs = dict["attributes"] as? [String: Any],
              let name = attrs["name"] as? String, !name.isEmpty else { return nil }
        let coverStr = artworkURL(from: attrs["artwork"])
        let descObj = attrs["description"] as? [String: Any]
        let desc = (descObj?["standard"] as? String) ?? (descObj?["short"] as? String)
        let playParams = (attrs["playParams"] as? [String: Any]) ?? [:]
        let globalID = (playParams["globalId"] as? String) ?? (rawID.hasPrefix("p.") ? "" : rawID)
        var pl = ProviderPlaylist(
            id: stableID("am:playlist:\(rawID)"),
            name: name,
            coverURL: coverStr.isEmpty ? nil : URL(string: coverStr),
            trackCount: 0,
            source: .appleMusic
        )
        pl.appleMusic = AppleMusicPlaylistReference(
            playlistID: rawID,
            catalogID: globalID,
            description: desc,
            isLiked: false
        )
        return pl
    }

    private func parseAlbum(_ dict: [String: Any]) -> ProviderAlbum? {
        guard let rawID = dict["id"] as? String, !rawID.isEmpty,
              let attrs = dict["attributes"] as? [String: Any],
              let name = attrs["name"] as? String, !name.isEmpty else { return nil }
        let coverStr = artworkURL(from: attrs["artwork"])
        return ProviderAlbum(
            id: rawID,
            name: name,
            artistName: (attrs["artistName"] as? String) ?? "",
            coverURL: coverStr.isEmpty ? nil : URL(string: coverStr),
            source: .appleMusic,
            trackCount: attrs["trackCount"] as? Int
        )
    }

    private func parseArtist(_ dict: [String: Any]) -> ProviderArtist? {
        guard let rawID = dict["id"] as? String, !rawID.isEmpty,
              let attrs = dict["attributes"] as? [String: Any],
              let name = attrs["name"] as? String, !name.isEmpty else { return nil }
        let pic = artworkURL(from: attrs["artwork"])
        return ProviderArtist(
            id: rawID,
            name: name,
            coverURL: pic.isEmpty ? nil : URL(string: pic),
            source: .appleMusic
        )
    }

    // MARK: - TTML Parser

    private func parseTTML(_ ttml: String) -> (lrc: String, yrc: String) {
        guard let pRegex = try? NSRegularExpression(pattern: #"<p\b([^>]*)>([\s\S]*?)</p>"#),
              let spanRegex = try? NSRegularExpression(pattern: #"<span\b([^>]*)>([\s\S]*?)</span>"#) else {
            return ("", "")
        }
        let fullRange = NSRange(ttml.startIndex..., in: ttml)
        let pMatches = pRegex.matches(in: ttml, range: fullRange)

        struct LineRow {
            let beginMS: Int
            let endMS: Int?
            let text: String
            let tokens: [(text: String, beginMS: Int?, endMS: Int?)]
        }

        var rows: [LineRow] = []
        for match in pMatches {
            guard let headRange = Range(match.range(at: 1), in: ttml),
                  let bodyRange = Range(match.range(at: 2), in: ttml) else { continue }
            let head = String(ttml[headRange])
            let body = String(ttml[bodyRange])
            let role = xmlAttr(head, name: "ttm:role") ?? xmlAttr(head, name: "itunes:role") ?? ""
            if role.hasPrefix("x-") { continue }
            guard let beginMS = parseTTMLTimeMS(xmlAttr(head, name: "begin")) else { continue }
            let endMS = parseTTMLTimeMS(xmlAttr(head, name: "end"))

            let bodyNSRange = NSRange(body.startIndex..., in: body)
            let spanMatches = spanRegex.matches(in: body, range: bodyNSRange)
            var tokens: [(text: String, beginMS: Int?, endMS: Int?)] = []
            for sm in spanMatches {
                guard let sHeadR = Range(sm.range(at: 1), in: body),
                      let sBodyR = Range(sm.range(at: 2), in: body) else { continue }
                let sHead = String(body[sHeadR])
                let sRole = xmlAttr(sHead, name: "ttm:role") ?? xmlAttr(sHead, name: "itunes:role") ?? ""
                if sRole.hasPrefix("x-") { continue }
                let sText = cleanXMLText(String(body[sBodyR]))
                if !sText.isEmpty {
                    tokens.append((sText, parseTTMLTimeMS(xmlAttr(sHead, name: "begin")), parseTTMLTimeMS(xmlAttr(sHead, name: "end"))))
                }
            }

            let lineText: String
            if tokens.isEmpty {
                if !spanMatches.isEmpty { continue }
                lineText = cleanXMLText(body).trimmingCharacters(in: .whitespacesAndNewlines)
                if lineText.isEmpty { continue }
                tokens = [(lineText, nil, nil)]
            } else {
                lineText = tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if lineText.isEmpty { continue }
            }
            rows.append(LineRow(beginMS: beginMS, endMS: endMS, text: lineText, tokens: tokens))
        }

        guard !rows.isEmpty else { return ("", "") }
        var lrcLines: [String] = []
        var yrcLines: [String] = []
        var wordLevelCount = 0

        for (i, row) in rows.enumerated() {
            let nextBegin = (i + 1 < rows.count) ? rows[i + 1].beginMS : (row.beginMS + 4000)
            let lineEnd = max(row.beginMS + 500, row.endMS ?? nextBegin)
            lrcLines.append("[\(formatLRCStamp(row.beginMS))]\(row.text)")

            let allTimed = row.tokens.allSatisfy { $0.beginMS != nil }
            if allTimed && !row.tokens.isEmpty {
                wordLevelCount += 1
                var cells: [String] = []
                for (k, tk) in row.tokens.enumerated() {
                    let start = tk.beginMS ?? row.beginMS
                    let fallbackEnd = (k + 1 < row.tokens.count) ? (row.tokens[k + 1].beginMS ?? lineEnd) : lineEnd
                    let end = max(start + 80, tk.endMS ?? fallbackEnd)
                    let safe = tk.text.replacingOccurrences(of: "(", with: "（").replacingOccurrences(of: ")", with: "）")
                    cells.append("(\(start),\(end - start))\(safe)")
                }
                yrcLines.append("[\(row.beginMS),\(lineEnd - row.beginMS)]\(cells.joined())")
            }
        }

        let useYRC = wordLevelCount >= 2 && wordLevelCount * 2 >= rows.count
        return (lrcLines.joined(separator: "\n"), useYRC ? yrcLines.joined(separator: "\n") : "")
    }

    private func xmlAttr(_ head: String, name: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        guard let regex = try? NSRegularExpression(pattern: #"\b\#(escaped)\s*=\s*"([^"]*)""#),
              let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let range = Range(match.range(at: 1), in: head) else {
            return nil
        }
        return String(head[range])
    }

    private func parseTTMLTimeMS(_ raw: String?) -> Int? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasSuffix("ms"), let v = Double(s.dropLast(2)) { return Int(v.rounded()) }
        if s.hasSuffix("s"), let v = Double(s.dropLast()) { return Int((v * 1000).rounded()) }
        let parts = s.split(separator: ":")
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) {
            return Int(((h * 3600 + m * 60 + sec) * 1000).rounded())
        }
        if parts.count == 2, let m = Double(parts[0]), let sec = Double(parts[1]) {
            return Int(((m * 60 + sec) * 1000).rounded())
        }
        if let sec = Double(s) {
            return Int((sec * 1000).rounded())
        }
        return nil
    }

    private func formatLRCStamp(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let cs = (clamped + 5) / 10
        let mm = cs / 6000
        let ss = (cs % 6000) / 100
        let cc = cs % 100
        return String(format: "%02d:%02d.%02d", mm, ss, cc)
    }

    private func cleanXMLText(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return stripped
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}
