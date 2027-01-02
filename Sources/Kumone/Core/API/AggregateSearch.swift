import Foundation

/// Scope of a catalog search query: either all 5 platforms merged or a single platform.
enum SearchScope: Hashable, Identifiable, Sendable {
    case aggregate
    case platform(MusicPlatform)

    var id: String {
        switch self {
        case .aggregate: return "aggregate"
        case .platform(let p): return p.rawValue
        }
    }

    var title: String {
        switch self {
        case .aggregate: return "聚合"
        case .platform(let p): return p.shortBadge
        }
    }
}

enum AggregatedArtist: Identifiable, Hashable {
    case standard(ArtistSummary, MusicPlatform)
    case qq(QQMusicAuth.ArtistSummary)

    var id: String {
        switch self {
        case .standard(let a, let p): return "\(p.rawValue):\(a.id)"
        case .qq(let a): return "qq:\(a.id)"
        }
    }

    var platform: MusicPlatform {
        switch self {
        case .standard(_, let p): return p
        case .qq: return .qq
        }
    }

    var name: String {
        switch self {
        case .standard(let a, _): return a.name
        case .qq(let a): return a.name
        }
    }

    var coverURL: URL? {
        switch self {
        case .standard(let a, _): return a.picUrl?.resizedImageURL(256)
        case .qq(let a): return a.coverURL.resizedImageURL(256) ?? URL(string: a.coverURL)
        }
    }
}

enum AggregatedAlbum: Identifiable, Hashable {
    case standard(AlbumSummary, MusicPlatform)
    case qq(QQMusicAuth.AlbumSummary)

    var id: String {
        switch self {
        case .standard(let a, let p): return "\(p.rawValue):\(a.id)"
        case .qq(let a): return "qq:\(a.id)"
        }
    }

    var platform: MusicPlatform {
        switch self {
        case .standard(_, let p): return p
        case .qq: return .qq
        }
    }

    var name: String {
        switch self {
        case .standard(let a, _): return a.name
        case .qq(let a): return a.name
        }
    }

    var artistName: String {
        switch self {
        case .standard(let a, _): return a.artistName
        case .qq(let a): return a.artistName
        }
    }

    var coverURL: URL? {
        switch self {
        case .standard(let a, _): return a.picUrl?.resizedImageURL(384)
        case .qq(let a): return a.coverURL.resizedImageURL(384) ?? URL(string: a.coverURL)
        }
    }
}

enum AggregatedPlaylist: Identifiable, Hashable {
    case standard(PlaylistSummary, MusicPlatform)
    case qq(QQMusicAuth.PlaylistSummary)

    var id: String {
        switch self {
        case .standard(let p, let plat): return "\(plat.rawValue):\(p.id)"
        case .qq(let p): return "qq:\(p.id)"
        }
    }

    var platform: MusicPlatform {
        switch self {
        case .standard(_, let p): return p
        case .qq: return .qq
        }
    }

    var name: String {
        switch self {
        case .standard(let p, _): return p.name
        case .qq(let p): return p.name
        }
    }

    var coverURL: URL? {
        switch self {
        case .standard(let p, _): return p.coverURL?.resizedImageURL(384)
        case .qq(let p): return p.coverURL.resizedImageURL(384) ?? URL(string: p.coverURL)
        }
    }

    var playCount: Int {
        switch self {
        case .standard(let p, _): return p.playCount
        case .qq: return 0
        }
    }
}

/// Multi-platform parallel search with Reciprocal Rank Fusion and Coda-aligned identity deduplication.
enum AggregateSearchEngine {
    struct Hit<Item>: Sendable where Item: Sendable {
        let item: Item
        let platform: MusicPlatform
        let rank: Int
    }

    struct MergedResults {
        var songs: [Track] = []
        var artists: [AggregatedArtist] = []
        var albums: [AggregatedAlbum] = []
        var playlists: [AggregatedPlaylist] = []
    }

    private struct ProviderBatch: Sendable {
        let platform: MusicPlatform
        var songs: [Track] = []
        var artists: [ArtistSummary] = []
        var albums: [AlbumSummary] = []
        var playlists: [PlaylistSummary] = []
        var qqArtists: [QQMusicAuth.ArtistSummary] = []
        var qqAlbums: [QQMusicAuth.AlbumSummary] = []
        var qqPlaylists: [QQMusicAuth.PlaylistSummary] = []
    }

    static func search(
        query: String,
        kind: MusicAPI.SearchType,
        limit: Int,
        priorityOrder: [MusicPlatform] = MusicPlatform.allCases
    ) async -> MergedResults {
        let batches = await fetchAllPlatforms(query: query, kind: kind, limit: limit)
        var results = MergedResults()

        var songHits: [Hit<Track>] = []
        var artistHits: [Hit<AggregatedArtist>] = []
        var albumHits: [Hit<AggregatedAlbum>] = []
        var playlistHits: [Hit<AggregatedPlaylist>] = []

        for batch in batches {
            for (rank, track) in batch.songs.enumerated() {
                songHits.append(Hit(item: track, platform: batch.platform, rank: rank))
            }
            if batch.platform == .qq {
                for (rank, a) in batch.qqArtists.enumerated() {
                    artistHits.append(Hit(item: .qq(a), platform: .qq, rank: rank))
                }
                for (rank, al) in batch.qqAlbums.enumerated() {
                    albumHits.append(Hit(item: .qq(al), platform: .qq, rank: rank))
                }
                for (rank, p) in batch.qqPlaylists.enumerated() {
                    playlistHits.append(Hit(item: .qq(p), platform: .qq, rank: rank))
                }
            } else {
                for (rank, a) in batch.artists.enumerated() {
                    artistHits.append(Hit(item: .standard(a, batch.platform), platform: batch.platform, rank: rank))
                }
                for (rank, al) in batch.albums.enumerated() {
                    albumHits.append(Hit(item: .standard(al, batch.platform), platform: batch.platform, rank: rank))
                }
                for (rank, p) in batch.playlists.enumerated() {
                    playlistHits.append(Hit(item: .standard(p, batch.platform), platform: batch.platform, rank: rank))
                }
            }
        }

        if !songHits.isEmpty {
            results.songs = mergeAndRank(
                hits: songHits,
                priorityOrder: priorityOrder,
                keyFor: songBucketKey,
                sameIdentity: sameSong,
                prefer: prefersSong
            )
        }
        if !artistHits.isEmpty {
            results.artists = mergeAndRank(
                hits: artistHits,
                priorityOrder: priorityOrder,
                keyFor: { normalizeKey($0.name) },
                sameIdentity: { normalizeKey($0.name) == normalizeKey($1.name) },
                prefer: { ($0.coverURL != nil) && ($1.coverURL == nil) }
            )
        }
        if !albumHits.isEmpty {
            results.albums = mergeAndRank(
                hits: albumHits,
                priorityOrder: priorityOrder,
                keyFor: { normalizeKey(RecordingTitle($0.name).base) },
                sameIdentity: sameAlbum,
                prefer: { ($0.coverURL != nil) && ($1.coverURL == nil) }
            )
        }
        if !playlistHits.isEmpty {
            // Playlists with identical names may come from different creators: interleave by RRF without dedup.
            results.playlists = playlistHits
                .sorted {
                    if $0.rank != $1.rank { return $0.rank < $1.rank }
                    return priorityIndex($0.platform, in: priorityOrder) < priorityIndex($1.platform, in: priorityOrder)
                }
                .map(\.item)
        }
        return results
    }

    private static func fetchAllPlatforms(
        query: String,
        kind: MusicAPI.SearchType,
        limit: Int
    ) async -> [ProviderBatch] {
        await withTaskGroup(of: ProviderBatch?.self) { group in
            for platform in MusicPlatform.allCases {
                group.addTask {
                    do {
                        return try await withTimeout(seconds: 3.5) {
                            await fetchOne(platform: platform, query: query, kind: kind, limit: limit)
                        }
                    } catch {
                        return nil
                    }
                }
            }
            var batches: [ProviderBatch] = []
            for await batch in group {
                if let batch { batches.append(batch) }
            }
            return batches
        }
    }

    private static func withTimeout<T: Sendable>(seconds: Double, operation: @escaping @Sendable () async -> T) async throws -> T {
        // A task group waits for a cancelled provider to exit. Stop listening
        // at the deadline even if the underlying SDK ignores cancellation.
        try Task.checkCancellation()
        let (stream, continuation) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let request = Task {
            let value = await operation()
            continuation.yield(value)
            continuation.finish()
        }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            continuation.finish()
        }
        defer {
            deadline.cancel()
            request.cancel()
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        guard let value = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return value
    }

    private static func fetchOne(platform: MusicPlatform, query: String, kind: MusicAPI.SearchType, limit: Int) async -> ProviderBatch {
        var batch = ProviderBatch(platform: platform)
        switch platform {
        case .netease:
            if let res = try? await MusicAPI.search(query, type: kind, limit: limit, useActivePlatform: false) {
                batch.songs = res.songs ?? []
                batch.artists = res.artists ?? []
                batch.albums = res.albums ?? []
                batch.playlists = res.playlists ?? []
            }
        case .qq:
            let qq = QQMusicAuth.shared
            switch kind {
            case .songs: batch.songs = await qq.searchSongs(query: query, limit: limit)
            case .artists: batch.qqArtists = await qq.searchArtists(query: query, limit: limit)
            case .albums: batch.qqAlbums = await qq.searchAlbums(query: query, limit: limit)
            case .playlists: batch.qqPlaylists = await qq.searchPlaylists(query: query, limit: limit)
            default: break
            }
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            if let res = try? await ExtraPlatformRouter.shared.search(query, type: kind, limit: limit, offset: 0, platform: platform) {
                batch.songs = res.songs ?? []
                batch.artists = res.artists ?? []
                batch.albums = res.albums ?? []
                batch.playlists = res.playlists ?? []
            }
        }
        return batch
    }

    // MARK: - Identity & RRF Ranking

    private static func priorityIndex(_ platform: MusicPlatform, in order: [MusicPlatform]) -> Int {
        order.firstIndex(of: platform) ?? Int.max
    }

    struct Group<Item: Sendable> {
        let seed: Hit<Item>
        var bestPerPlatform: [MusicPlatform: Hit<Item>]
        var representative: Hit<Item>
    }

    private static func mergeAndRank<Item: Sendable>(
        hits: [Hit<Item>],
        priorityOrder: [MusicPlatform],
        keyFor: (Item) -> String,
        sameIdentity: (Item, Item) -> Bool,
        prefer: (Item, Item) -> Bool
    ) -> [Item] {
        var groups: [Group<Item>] = []
        var buckets: [String: [Int]] = [:]

        for hit in hits {
            let key = keyFor(hit.item)
            var matchedIndex: Int?
            if !key.isEmpty, let candidates = buckets[key] {
                for idx in candidates where sameIdentity(groups[idx].seed.item, hit.item) {
                    matchedIndex = idx
                    break
                }
            }
            if let idx = matchedIndex {
                let existing = groups[idx].bestPerPlatform[hit.platform]
                if existing == nil || hit.rank < existing!.rank {
                    groups[idx].bestPerPlatform[hit.platform] = hit
                }
                let rep = groups[idx].representative
                let betterPlayable = prefer(hit.item, rep.item)
                let repBetter = prefer(rep.item, hit.item)
                if betterPlayable || (!repBetter && priorityIndex(hit.platform, in: priorityOrder) < priorityIndex(rep.platform, in: priorityOrder)) {
                    groups[idx].representative = hit
                }
            } else {
                let idx = groups.count
                groups.append(Group(seed: hit, bestPerPlatform: [hit.platform: hit], representative: hit))
                if !key.isEmpty {
                    buckets[key, default: []].append(idx)
                }
            }
        }

        let scored = groups.map { group -> (Double, Int, Item) in
            let rrf = group.bestPerPlatform.values.reduce(0.0) { $0 + 1.0 / (10.0 + Double($1.rank + 1)) }
            let bestRank = group.bestPerPlatform.values.map(\.rank).min() ?? Int.max
            return (rrf, bestRank, group.representative.item)
        }
        return scored.sorted {
            if abs($0.0 - $1.0) > 1e-9 { return $0.0 > $1.0 }
            return $0.1 < $1.1
        }.map(\.2)
    }

    private static func songBucketKey(_ track: Track) -> String {
        let parsed = RecordingTitle(track.name)
        return normalizeKey(parsed.base)
    }

    private static func sameSong(_ a: Track, _ b: Track) -> Bool {
        let ta = RecordingTitle(a.name)
        let tb = RecordingTitle(b.name)
        guard normalizeKey(ta.base) == normalizeKey(tb.base), ta.versions == tb.versions else { return false }
        let artA = artistKeys(a.artistNames)
        let artB = artistKeys(b.artistNames)
        if !artA.isEmpty && !artB.isEmpty && artA.isDisjoint(with: artB) { return false }
        let durA = a.durationMS, durB = b.durationMS
        if durA > 0, durB > 0 {
            let maxDelta = (ta.versions.contains("live") || tb.versions.contains("live")) ? 1_500 : 3_500
            if abs(durA - durB) > maxDelta { return false }
        }
        return true
    }

    private static func sameAlbum(_ a: AggregatedAlbum, _ b: AggregatedAlbum) -> Bool {
        let ta = RecordingTitle(a.name)
        let tb = RecordingTitle(b.name)
        guard normalizeKey(ta.base) == normalizeKey(tb.base), ta.versions == tb.versions else { return false }
        let artA = artistKeys(a.artistName)
        let artB = artistKeys(b.artistName)
        return artA.isEmpty || artB.isEmpty || !artA.isDisjoint(with: artB)
    }

    private static func prefersSong(_ a: Track, _ b: Track) -> Bool {
        if a.noCopyright != b.noCopyright { return !a.noCopyright }
        let covA = !(a.album.picUrl ?? "").isEmpty
        let covB = !(b.album.picUrl ?? "").isEmpty
        return covA && !covB
    }

    private static func artistKeys(_ raw: String) -> Set<String> {
        let seps = CharacterSet(charactersIn: "、/,，;；&")
        var set: Set<String> = []
        for part in raw.components(separatedBy: seps) {
            let k = normalizeKey(part)
            if !k.isEmpty { set.insert(k) }
        }
        return set
    }

    private static func normalizeKey(_ raw: String) -> String {
        RecordingMatcher.normalized(raw)
    }
}
