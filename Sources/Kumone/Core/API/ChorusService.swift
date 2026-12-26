import Foundation

/// A single chorus interval of a song, in seconds.
struct ChorusSegment: Equatable, Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
}

/// Prefer native timing, then the same recording on another catalogue.
actor ChorusService {
    static let shared = ChorusService()

    private var cache: [String: [ChorusSegment]] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 500

    func segments(for track: Track) async -> [ChorusSegment] {
        let origin = await CrossPlatformTrackMatcher.originPlatform(for: track)
        let key = "\(origin.rawValue):\(track.id):\(track.isCloud):\(track.platformSong?.kugouHash ?? ""):\(track.durationMS)"
        if let cached = cache[key] {
            return cached
        }

        var resolved: [ChorusSegment] = []
        let directNetease = origin == .netease && !track.isCloud && track.id > 0
        if directNetease {
            resolved = (try? await MusicAPI.songChorus(id: track.id)) ?? []
        }
        if resolved.isEmpty && !Task.isCancelled {
            resolved = await kugouChorus(for: track)
        }
        if resolved.isEmpty && !directNetease && !Task.isCancelled {
            resolved = await matchAndFetchNeteaseChorus(for: track)
        }
        guard !Task.isCancelled, !resolved.isEmpty else { return [] }
        store(resolved, forKey: key)
        return resolved
    }

    private func store(_ segments: [ChorusSegment], forKey key: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > maxCacheEntries {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        cache[key] = segments
    }

    private func kugouChorus(for track: Track) async -> [ChorusSegment] {
        var hashes: [String] = []
        if let hash = track.platformSong?.kugouHash, !hash.isEmpty {
            hashes = [hash]
        } else {
            let artist = track.artists.first?.name ?? track.artistNames
            guard !track.name.isEmpty, !artist.isEmpty else { return [] }
            let query = track.name + " " + artist
            guard let hits = try? await ExtraPlatformRouter.shared.search(
                query, type: .songs, limit: 12, offset: 0, platform: .kugou
            ).songs else { return [] }
            hashes = Array(rankCandidates(track, hits).compactMap { $0.platformSong?.kugouHash }.prefix(2))
        }
        let payload = hashes.filter { $0.range(of: #"^[a-fA-F0-9]{32}$"#, options: .regularExpression) != nil }
            .map { ["hash": $0.uppercased()] }
        guard !payload.isEmpty, !Task.isCancelled,
              let data = try? JSONEncoder().encode(payload),
              var parts = URLComponents(string: "https://expendablekmrcdn.kugou.com/v1/audio_climax/audio") else { return [] }
        parts.queryItems = [URLQueryItem(name: "data", value: String(decoding: data, as: UTF8.self))]
        guard let url = parts.url,
              let (body, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 6)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return Self.parseKugou(body, durationMS: track.durationMS)
    }

    // One row per requested recording. The service can return a canonical hash
    // for a different bitrate. Never concatenate regions from different rows.
    static func parseKugou(_ body: Data, durationMS: Int) -> [ChorusSegment] {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["status"] as? Int == 1, let rows = json["data"] as? [[String: Any]] else { return [] }
        for row in rows {
            guard let start = Int(String(describing: row["start_time"] ?? "")),
                  let end = Int(String(describing: row["end_time"] ?? "")),
                  start >= 0, end > start, durationMS <= 0 || end <= durationMS + 1000,
                  durationMS <= 0 || start < durationMS else { continue }
            let limit = durationMS > 0 ? min(end, durationMS) : end
            return [ChorusSegment(startTime: Double(start) / 1000, endTime: Double(limit) / 1000)]
        }
        return []
    }

    private func matchAndFetchNeteaseChorus(for track: Track) async -> [ChorusSegment] {
        let artistHint = track.artists.first?.name ?? track.artistNames
        let rawQuery = (track.name + " " + artistHint).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawQuery.isEmpty else { return [] }
        let stripped = PlaybackTrackMatch.strippedTitle(track.name)
        let altQuery = stripped.isEmpty ? rawQuery : (stripped + " " + artistHint).trimmingCharacters(in: .whitespacesAndNewlines)
        let queries = altQuery == rawQuery ? [rawQuery] : [rawQuery, altQuery]

        var seen = Set<Int>()
        var candidates: [Track] = []
        for q in queries {
            guard !Task.isCancelled else { return [] }
            guard let hits = try? await MusicAPI.search(q, type: .songs, limit: 12, useActivePlatform: false).songs else {
                continue
            }
            for hit in hits where hit.id > 0 && seen.insert(hit.id).inserted {
                candidates.append(hit)
            }
            if !rankCandidates(track, candidates).isEmpty { break }
        }

        let ranked = rankCandidates(track, candidates)
        for candidate in ranked.prefix(2) {
            guard !Task.isCancelled else { return [] }
            if let segments = try? await MusicAPI.songChorus(id: candidate.id), !segments.isEmpty {
                return segments
            }
        }
        return []
    }

    /// Metadata matching is independent of playback rights.
    private func rankCandidates(_ source: Track, _ candidates: [Track]) -> [Track] {
        func normalized(_ s: String) -> String {
            s.precomposedStringWithCompatibilityMapping.lowercased()
                .replacingOccurrences(of: #"[\s\p{P}\p{S}]+"#, with: "", options: .regularExpression)
        }
        func artists(_ track: Track) -> Set<String> {
            let parts = track.artistNames.components(separatedBy: CharacterSet(charactersIn: "、/,，;；&"))
            return Set(parts.map(normalized).filter { !$0.isEmpty })
        }
        func edition(_ track: Track) -> String {
            let name = track.name.lowercased()
            guard let range = name.range(of: "live|现场|伴奏|纯音乐|remix|dj|翻唱|cover", options: .regularExpression) else { return "" }
            return String(name[range])
        }

        let title = normalized(PlaybackTrackMatch.strippedTitle(source.name))
        guard !title.isEmpty else { return [] }
        let names = artists(source)
        let sourceEdition = edition(source)

        var scored: [(track: Track, score: Int, delta: Int)] = []
        for item in candidates {
            guard normalized(PlaybackTrackMatch.strippedTitle(item.name)) == title else { continue }
            let other = artists(item)
            let shared = !names.isDisjoint(with: other)
            guard shared, sourceEdition == edition(item) else { continue }
            let delta = source.durationMS > 0 && item.durationMS > 0 ? abs(source.durationMS - item.durationMS) : 0
            guard delta <= 3_500 else { continue }
            let score = source.durationMS > 0 && item.durationMS > 0 ? 1 : 0
            scored.append((item, score, delta))
        }
        return scored.sorted {
            $0.score == $1.score ? $0.delta < $1.delta : $0.score > $1.score
        }.map(\.track)
    }
}
