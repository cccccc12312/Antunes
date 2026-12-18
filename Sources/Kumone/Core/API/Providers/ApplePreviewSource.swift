import Foundation

/// Apple Music 目录试听源。
///
/// 完整播放 Apple Music 需要与开发者账号绑定的 MusicKit 权限加订阅，
/// 自签名安装拿不到；但 iTunes Search API 是公开接口，返回的
/// `previewUrl` 是约 30 秒的试听音频，无需订阅或登录。这一层只做
/// 兜底：按歌名 + 歌手在 Apple 目录里找同一首歌，拿到试听直链
/// 交给现有播放管线，队列、歌词、进度、锁屏都照常工作，只是
/// 实际能听的只有试听片段。
enum ApplePreviewSource {
    /// 试听片段的标称时长（毫秒），进度条与锁屏按它显示。
    static let previewDurationMS = 30_000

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

    private struct SearchResponse: Decodable {
        struct Item: Decodable {
            let trackName: String?
            let artistName: String?
            let previewUrl: String?
            let trackTimeMillis: Int?
        }
        let results: [Item]
    }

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
                let items = try await search(term: term, country: country)
                sawResponse = true
                if let url = bestMatch(in: items, for: track) {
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

    private static func search(term: String, country: String) async throws -> [SearchResponse.Item] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = components.url else { return [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        var request = URLRequest(url: url)
        request.setValue("Antunes", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              data.count <= 1_048_576 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(SearchResponse.self, from: data).results
    }

    /// 先用跨平台匹配规则过滤（歌名、歌手、时长），再在候选里挑
    /// 歌名完全一致、时长最接近的一条。
    private static func bestMatch(in items: [SearchResponse.Item], for track: Track) -> URL? {
        let candidates: [(url: URL, exactTitle: Bool, durationGap: Int)] = items.compactMap { item in
            guard let title = item.trackName, let preview = item.previewUrl,
                  let url = PlaybackSources.mediaURL(preview),
                  PlaybackTrackMatch.matches(track, title: title,
                                             artist: item.artistName ?? "",
                                             durationMS: Double(item.trackTimeMillis ?? 0))
            else { return nil }
            let gap = item.trackTimeMillis.map { abs($0 - track.durationMS) } ?? Int.max
            return (url, PlaybackTrackMatch.key(title) == PlaybackTrackMatch.key(track.name), gap)
        }
        return candidates.sorted {
            if $0.exactTitle != $1.exactTitle { return $0.exactTitle }
            return $0.durationGap < $1.durationGap
        }.first?.url
    }
}
