import Foundation

/// A single chorus interval of a song, in seconds.
struct ChorusSegment: Equatable, Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
}

/// Fetches and caches chorus intervals for any track (Netease directly, and
/// other platforms / cloud tracks via automatic Netease track matching).
actor ChorusService {
    static let shared = ChorusService()

    private var cache: [String: [ChorusSegment]] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 500

    func segments(for track: Track) async -> [ChorusSegment] {
        let origin = await CrossPlatformTrackMatcher.originPlatform(for: track)
        let key = "\(origin.rawValue):\(track.id):\(track.isCloud ? 1 : 0)"
        if let cached = cache[key] {
            return cached
        }

        let resolved: [ChorusSegment]
        if origin == .netease && !track.isCloud && track.id > 0 {
            resolved = (try? await MusicAPI.songChorus(id: track.id)) ?? []
        } else {
            resolved = await matchAndFetchNeteaseChorus(for: track)
        }

        guard !Task.isCancelled else { return resolved }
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

    /// Ranks Netease candidates for chorus lookup. Unlike library matching,
    /// tracks without Netease playback copyright are kept because `/song/chorus`
    /// still returns accurate chorus timestamps for them.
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
            if !names.isEmpty && !other.isEmpty && !shared { continue }
            let delta = source.durationMS > 0 && item.durationMS > 0 ? abs(source.durationMS - item.durationMS) : 0
            if delta > 10_000 { continue }
            let sameEdition = sourceEdition == edition(item)
            let closeDuration = delta <= 3_500
            let score = (shared ? 4 : 0) + (sameEdition ? 2 : 0) + (closeDuration ? 1 : 0)
            scored.append((item, score, delta))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.delta < rhs.delta
            }
            .map(\.track)
    }
}
