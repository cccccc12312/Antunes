import CryptoKit
import Foundation

/// Apple Music 目录试听源。
///
/// 完整播放 Apple Music 需要与开发者账号绑定的 MusicKit 权限加订阅，
/// 自签名安装拿不到，第三方也无法真正登录 Apple Music 账号；但
/// iTunes Search / Lookup / RSS 都是公开接口，返回的 `previewUrl`
/// 是约 30 秒的试听音频，无需订阅或登录。这一层有两种用法：
/// 1. 播放来源兜底：按歌名 + 歌手在 Apple 目录里找同一首歌；
/// 2. 聚合登录里的 Apple Music 平台页：直接搜索 / 看榜单并点播试听。
/// 两条路拿到的试听直链都交给现有播放管线，队列、进度、锁屏照常
/// 工作，只是实际能听的只有试听片段，并如实标注。
enum ApplePreviewSource {
    /// 试听片段的标称时长（毫秒），进度条与锁屏按它显示。
    static let previewDurationMS = 30_000

    /// Apple 目录里的一首歌（只有试听，没有整曲）。
    struct Song: Identifiable, Hashable, Sendable {
        /// iTunes 目录 id。
        let appleID: Int
        let title: String
        let artist: String
        let album: String
        let artworkURL: URL?
        let previewURL: URL
        /// 整曲时长（毫秒），仅作展示；实际可播约 30 秒。
        let durationMS: Int

        var id: Int { appleID }

        /// App 内部曲目 id：哈希到独立命名空间，避免与五大平台撞号。
        var trackID: Int { ApplePreviewSource.trackID(forAppleID: appleID) }

        /// 转成播放队列用的 Track，并把试听直链登记进注册表，
        /// 播放器解析时凭 trackID 直接装试听，不进任何平台官方链路。
        var track: Track {
            ApplePreviewSource.register(self)
            return Track(
                id: trackID,
                name: title,
                artists: artist.isEmpty ? [] : [ArtistRef(id: 0, name: artist)],
                album: AlbumRef(id: 0, name: album, picUrl: artworkURL?.absoluteString),
                durationMS: durationMS
            )
        }
    }

    static func trackID(forAppleID appleID: Int) -> Int {
        let digest = SHA256.hash(data: Data("apple:track:\(appleID)".utf8))
        let raw = digest.prefix(6).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int((raw & 0x0FFF_FFFF_FFFF) + 10_000_000_000)
    }

    // MARK: - 试听直链注册表

    /// trackID → previewUrl。持久化到 UserDefaults，冷启动恢复队列后
    /// Apple 曲目仍能直接起播；同时也是「这首是 Apple 试听」的判据，
    /// 下载链据此拦截，不让试听片段被当整曲落盘。
    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private let defaultsKey = "applePreviewRegistry.v1"
        private var values: [String: String]?

        private func loadLocked() -> [String: String] {
            if let values { return values }
            let stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
            values = stored
            return stored
        }

        func url(forTrackID trackID: Int) -> URL? {
            lock.lock()
            defer { lock.unlock() }
            guard let raw = loadLocked()[String(trackID)] else { return nil }
            return PlaybackSources.mediaURL(raw)
        }

        func contains(trackID: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return loadLocked()[String(trackID)] != nil
        }

        func store(trackID: Int, url: URL) {
            lock.lock()
            defer { lock.unlock() }
            var current = loadLocked()
            let key = String(trackID)
            guard current[key] != url.absoluteString else { return }
            // 只保留最近一批，注册表不无限增长；被清掉的旧曲目
            // 重新点播时会再次登记。
            if current.count >= 1024 { current.removeAll() }
            current[key] = url.absoluteString
            values = current
            UserDefaults.standard.set(current, forKey: defaultsKey)
        }
    }

    private static let registry = Registry()

    static func register(_ song: Song) {
        registry.store(trackID: song.trackID, url: song.previewURL)
    }

    /// 这首曲目登记过的 Apple 试听直链（聚合登录页点播的曲目）。
    static func registeredPreviewURL(forTrackID trackID: Int) -> URL? {
        registry.url(forTrackID: trackID)
    }

    static func isAppleTrack(_ trackID: Int) -> Bool {
        registry.contains(trackID: trackID)
    }

    // MARK: - 播放来源兜底（按已有曲目匹配）

    /// 命中与「查过但没有」都缓存，避免同一首歌反复搜索；
    /// 网络失败不缓存，下次播放还能重试。
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: URL?] = [:]

        func value(for key: String) -> URL?? {
            lock.lock()
            defer { lock.unlock() }
            return values[key]
        }

        func store(_ url: URL?, for key: String) {
            lock.lock()
            defer { lock.unlock() }
            // 只保留最近一批，队列很长时不无限增长。
            if values.count >= 256 { values.removeAll() }
            values[key] = url
        }
    }

    private static let cache = Cache()

    /// 找这首歌在 Apple 目录里的试听直链；没匹配或网络失败都返回 nil，
    /// 调用方按普通取链失败处理，不抛错、不重试。
    static func previewURL(for track: Track) async -> URL? {
        guard !track.isCloud, !track.name.isEmpty else { return nil }
        // 不同平台的歌曲 id 会撞号，缓存键带上歌名与歌手。
        let key = "\(track.id)|\(track.name)|\(track.artistNames)"
        if let cached = cache.value(for: key) { return cached }

        let term = [track.name, track.artists.first?.name]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var sawResponse = false
        for country in ["CN", "US"] {
            guard !Task.isCancelled else { return nil }
            do {
                let songs = try await search(term: term, country: country, limit: 10)
                sawResponse = true
                if let url = bestMatch(in: songs, for: track) {
                    cache.store(url, for: key)
                    return url
                }
            } catch {
                if error is CancellationError { return nil }
                // 单个区服失败不算数，换下一个；两个都失败才放弃。
                continue
            }
        }
        // 两个区服都正常返回却没有匹配：记下来，下次不再搜。
        if sawResponse { cache.store(nil, for: key) }
        return nil
    }

    /// 先用跨平台匹配规则过滤（歌名、歌手、时长），再在候选里挑
    /// 歌名完全一致、时长最接近的一条。
    private static func bestMatch(in songs: [Song], for track: Track) -> URL? {
        let candidates: [(url: URL, exactTitle: Bool, durationGap: Int)] = songs.compactMap { song in
            guard PlaybackTrackMatch.matches(track, title: song.title,
                                             artist: song.artist,
                                             durationMS: Double(song.durationMS))
            else { return nil }
            let gap = song.durationMS > 0 ? abs(song.durationMS - track.durationMS) : Int.max
            return (song.previewURL,
                    PlaybackTrackMatch.key(song.title) == PlaybackTrackMatch.key(track.name),
                    gap)
        }
        return candidates.sorted {
            if $0.exactTitle != $1.exactTitle { return $0.exactTitle }
            return $0.durationGap < $1.durationGap
        }.first?.url
    }

    // MARK: - 目录搜索与榜单（聚合登录 Apple 页）

    /// 搜索 Apple 目录。CN 区搜索接口目前基本返回空，自动回落 US 区；
    /// 两个区都无结果返回空数组，两个区都网络失败才抛错。
    static func searchCatalog(term: String, limit: Int = 30) async throws -> [Song] {
        let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var lastError: Error?
        for country in ["CN", "US"] {
            do {
                let songs = try await search(term: query, country: country, limit: limit)
                if !songs.isEmpty { return songs }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return []
    }

    /// 中国区热门歌曲榜（Apple 官方 RSS），再用 Lookup 批量补试听直链。
    /// RSS 本身不带 previewUrl；CN 区 Lookup 查不到的再试 US 区。
    static func topSongs(limit: Int = 50) async throws -> [Song] {
        let feed = try await fetch(ChartResponse.self,
                                   urlString: "https://rss.marketingtools.apple.com/api/v2/cn/music/most-played/\(limit)/songs.json")
        let ids = feed.feed.results.compactMap { Int($0.id) }
        guard !ids.isEmpty else { return [] }
        var byID: [Int: Song] = [:]
        for song in try await lookup(ids: ids, country: "CN") {
            byID[song.appleID] = song
        }
        let missing = ids.filter { byID[$0] == nil }
        if !missing.isEmpty, let fallback = try? await lookup(ids: missing, country: "US") {
            for song in fallback { byID[song.appleID] = song }
        }
        // 按榜单名次排序；没有试听直链的直接不展示。
        return ids.compactMap { byID[$0] }
    }

    // MARK: - 网络与解析

    private struct SearchResponse: Decodable {
        struct Item: Decodable {
            let trackId: Int?
            let trackName: String?
            let artistName: String?
            let collectionName: String?
            let artworkUrl100: String?
            let previewUrl: String?
            let trackTimeMillis: Int?
        }
        let results: [Item]
    }

    private struct ChartResponse: Decodable {
        struct Feed: Decodable {
            struct Entry: Decodable {
                let id: String
            }
            let results: [Entry]
        }
        let feed: Feed
    }

    private static func search(term: String, country: String, limit: Int) async throws -> [Song] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = components.url else { return [] }
        let response = try await fetch(SearchResponse.self, url: url)
        return response.results.compactMap(makeSong)
    }

    private static func lookup(ids: [Int], country: String) async throws -> [Song] {
        var components = URLComponents(string: "https://itunes.apple.com/lookup")!
        components.queryItems = [
            URLQueryItem(name: "id", value: ids.map(String.init).joined(separator: ",")),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = components.url else { return [] }
        let response = try await fetch(SearchResponse.self, url: url)
        return response.results.compactMap(makeSong)
    }

    private static func makeSong(_ item: SearchResponse.Item) -> Song? {
        guard let appleID = item.trackId,
              let title = item.trackName, !title.isEmpty,
              let preview = item.previewUrl,
              let previewURL = PlaybackSources.mediaURL(preview)
        else { return nil }
        // artworkUrl100 把尺寸段换大，列表和播放页共用一张清晰封面。
        let artwork = item.artworkUrl100
            .map { $0.replacingOccurrences(of: "100x100", with: "600x600") }
            .flatMap { PlaybackSources.mediaURL($0) }
        return Song(appleID: appleID,
                    title: title,
                    artist: item.artistName ?? "",
                    album: item.collectionName ?? "",
                    artworkURL: artwork,
                    previewURL: previewURL,
                    durationMS: item.trackTimeMillis ?? 0)
    }

    private static func fetch<T: Decodable>(_ type: T.Type, urlString: String) async throws -> T {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        return try await fetch(type, url: url)
    }

    /// 无 Cookie 临时会话、8 秒超时、响应限 2MB，失败抛错由调用方提示。
    private static func fetch<T: Decodable>(_ type: T.Type, url: URL) async throws -> T {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.setValue("Antunes", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 2_097_152 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(type, from: data)
    }
}
