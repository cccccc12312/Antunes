import Foundation

/// The original song anchors the style. Only tracks heard in this station can expand it.
@MainActor
final class SimilarStyleRadio {
    let seed: Track
    private let client = MusicClient(configuration: .ephemeral, persistsCookies: false)
    private var reference: Track?
    private var checkedReference = false
    private var artistPage = 0
    private var relatedIDs: [Int] = []
    private var relatedTags: [(Set<Int>, Set<String>)] = []
    private var offered: Set<String> = []
    private var offeredIDs: Set<Int> = []
    private var recentOffers: [(Int, String)] = []
    private(set) var heard: [Track] = []
    private var explored: Set<Int> = []
    private var playlistCursor = 0
    private var heardSeed = false
    private var profiles: [Int: StyleProfile] = [:]
    private var core = Set<Int>()
    private var cachedSeedProfile: StyleProfile?
    private var links: [Int: Double] = [:]
    private var signals: [Int: [String: Any]] = [:]
    private var rootPlaylistIDs = Set<Int>()
    private var artistSpacing: [String] = []
    private var qqPool: [Track] = []
    private var checkedQQ = false
    private var capacity = 30
    private var remaining = 0

    #if os(iOS)
    private var sampleAnalyzer: AutoMixAudioAnalyzer?
    private var checkedLocalSeed = false

    private func localSample(_ track: Track, scope: String) async {
        guard !Task.isCancelled, track.duration > 1, !track.isCloud,
              let lease = try? await OfflineStore.shared.acquire(accountScope: scope, trackID: track.id,
                    preferredQuality: nil, matchingDuration: track.duration, markPlayed: false) else { return }
        if sampleAnalyzer == nil { sampleAnalyzer = try? AutoMixAudioAnalyzer() }
        if let sample = try? await sampleAnalyzer?.localStyleSample(.init(songID: track.id,
                source: .init(url: lease.url), duration: track.duration, isDownloaded: true)) {
            let values = sample.normalizedEnergy
            let level = values.isEmpty ? 0 : Double(values.reduce(0, +)) / Double(values.count)
            observeAudio(id: track.id, bpm: sample.confidence >= 0.42 ? sample.bpm : 0, energy: level)
        }
        try? await OfflineStore.shared.release(lease)
    }

    func refineLocal(_ batch: [Track], scope: String?) async {
        guard let scope, !batch.isEmpty else { return }
        if !checkedLocalSeed {
            checkedLocalSeed = true
            await localSample(seed, scope: scope)
        }
        guard signals[seed.id]?["energy"] != nil || signals[seed.id]?["bpm"] != nil else { return }
        for track in batch.prefix(3) { await localSample(track, scope: scope) }
    }
    #endif

    func observeLyrics(_ text: String, id: Int) {
        if let mood = StyleProfile.lyricMood(text) {
            signals[id, default: [:]]["mood"] = mood
            if id == seed.id { cachedSeedProfile = nil }
        }
    }

    func observeAudio(id: Int, bpm: Double, energy: Double) {
        if id == seed.id { cachedSeedProfile = nil }
        if bpm.isFinite && bpm > 0 { signals[id, default: [:]]["bpm"] = bpm }
        if energy.isFinite && energy > 0 { signals[id, default: [:]]["energy"] = energy }
    }

    private func cachedMoods(_ ids: [Int]) async {
        guard let scope = AccountStore.shared.offlineScope else { return }
        for id in ids.prefix(40) where signals[id]?["mood"] == nil {
            if Task.isCancelled { return }
            if let text = await OfflineMetadataStore.shared.lyrics(trackID: id, scope: scope)?.lrc?.lyric {
                observeLyrics(text, id: id)
            }
        }
    }

    private func profile(_ track: Track, _ fields: [String: Any] = [:]) -> StyleProfile {
        let enriched = fields.merging(signals[track.id] ?? [:]) { _, value in value }
        return StyleProfile(track, enriched)
    }

    func eligible(_ track: Track) -> Bool {
        guard let link = links[track.id], let candidate = profiles[track.id] else { return true }
        let root = cachedSeedProfile ?? profile(seed)
        cachedSeedProfile = root
        return root.affinity(candidate.updating(signals[track.id]), link: link) >= 70
    }

    func didPlay(_ track: Track) {
        retryDelay = 5
        if track.id == seed.id { heardSeed = true; return }
        guard heard.last?.id != track.id, offeredIDs.contains(track.id) else { return }
        heard.removeAll { $0.id == track.id }
        heard.append(track)
        if heard.count > 120 { explored.remove(heard.removeFirst().id) }
    }

    func unavailable(_ id: Int) {
        heard.removeAll { $0.id == id }
        if id == seed.id { heardSeed = false }
    }

    func replay(excluding ids: Set<Int>) -> Track? {
        let choices = heard.filter { !ids.contains($0.id) && profiles[$0.id] != nil && eligible($0) }
        let spaced = choices.prefix(12).filter { !artistSpacing.contains(PlaybackTrackMatch.key($0.artists.first?.name ?? "")) }
        if let track = spaced.randomElement() { return track }
        if let track = choices.prefix(8).randomElement() { return track }
        return !heard.isEmpty && heardSeed && !ids.contains(seed.id) ? seed.preferringActiveOfficial(false) : nil
    }

    var loading: Task<Void, Never>?
    var retry: Task<Void, Never>?
    var retryDelay = 5

    init(seed: Track) { self.seed = seed }

    private func resolveReference() async throws -> Track? {
        if let reference { return reference }
        if !seed.isCloud, seed.id > 0, CrossPlatformTrackMatcher.originPlatform(for: seed) == .netease {
            return seed
        }
        guard let artist = seed.artists.first?.name, !artist.isEmpty else { return nil }
        let hits = try await MusicAPI.search(seed.name + " " + artist, type: .songs, limit: 15,
                                             useActivePlatform: false, using: client).songs ?? []
        return hits.first { hit in
            hit.id > 0 && !hit.artistNames.isEmpty &&
            PlaybackTrackMatch.matches(seed, hit) &&
            StyleProfile.edition(seed.name) == StyleProfile.edition(hit.name)
        }
    }

    private func catalog(_ path: String, _ payload: [String: Any]) async throws -> [String: Any] {
        let data = try await client.eapi(path, payload)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["code"] as? Int ?? 200) == 200 else { throw URLError(.badServerResponse) }
        return root
    }

    // The public similar-song feed often repeats the same five rows regardless of offset.
    // Broaden only by co-occurrence in distinct playlists that actually contain the seed.
    private func cooccurrences(_ id: Int) async throws -> [Int] {
        let root = try await catalog("/discovery/simiPlaylist", ["songid": id, "limit": 10, "offset": 0])
        let lists = root["playlists"] as? [[String: Any]] ?? []
        var checked: Set<Int> = []
        var counts: [Int: Int] = [:]
        var failures = 0
        var tags: [String: Int] = [:]
        var labels: [(Set<Int>, Set<String>)] = []
        for list in lists.prefix(5) {
            try Task.checkCancellation()
            guard let pid = list["id"] as? Int, checked.insert(pid).inserted else { continue }
            guard let page = try? await catalog("/v6/playlist/detail", ["id": pid, "n": 10, "s": 0]),
                  let playlist = page["playlist"] as? [String: Any],
                  let rows = playlist["trackIds"] as? [[String: Any]] else { failures += 1; continue }
            let ids = Set(rows.compactMap { $0["id"] as? Int })
            guard ids.contains(id) else { continue }
            let words = Set(playlist["tags"] as? [String] ?? [])
            labels.append((ids, words))
            for tag in words { tags[tag, default: 0] += 1 }
            for key in ids where key > 0 && key != id { counts[key, default: 0] += 1 }
        }
        let matches = counts.keys.filter { counts[$0, default: 0] >= 2 }.shuffled()
        relatedTags = labels
        if id == reference?.id {
            rootPlaylistIDs = Set(matches)
            let common = tags.filter { $0.value >= 2 }.sorted { $0.value > $1.value }.map(\.key)
            if let genre = common.first(where: { StyleProfile.genres.contains($0) }) {
                signals[seed.id, default: [:]]["genre"] = genre
            }
            if let mood = common.first(where: { StyleProfile.moods.contains($0) }), signals[seed.id]?["mood"] == nil {
                signals[seed.id, default: [:]]["mood"] = mood
            }
        }
        if matches.isEmpty && failures > 0 { throw URLError(.cannotLoadFromNetwork) }
        return matches.sorted { counts[$0, default: 0] > counts[$1, default: 0] }
    }

    private func enrich(_ ids: [Int]) async throws -> [Int: [String: Any]] {
        let query = "[" + ids.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        let page = try await catalog("/v3/song/detail", ["c": query])
        var metadata: [Int: [String: Any]] = [:]
        for item in page["songs"] as? [[String: Any]] ?? [] {
            if let id = item["id"] as? Int { metadata[id] = item }
        }
        return metadata
    }

    // Search public QQ playlists once and verify the recording in every list.
    private func qqCandidates() async -> [Track] {
        if !checkedQQ {
            checkedQQ = true
            let lists = await QQMusicAuth.shared.searchPlaylists(query: seed.name + " " + (seed.artists.first?.name ?? ""), limit: 3)
            var visited = Set<String>()
            var counts = [Int: Int]()
            var songs = [Int: Track]()
            for list in lists.prefix(3) where visited.insert(list.id).inserted {
                guard !Task.isCancelled else { return [] }
                guard let detail = try? await QQMusicAuth.shared.fetchPlaylistDetail(dissid: list.id, publicRead: true),
                      detail.tracks.contains(where: { PlaybackTrackMatch.matches(seed, $0) && StyleProfile.edition(seed.name) == StyleProfile.edition($0.name) }) else { continue }
                var unique = Set<Int>()
                for song in detail.tracks.prefix(500) where unique.insert(song.id).inserted {
                    counts[song.id, default: 0] += 1
                    songs[song.id] = song
                }
            }
            qqPool = songs.values.filter { counts[$0.id, default: 0] >= 2 }.shuffled()
        }
        let tracks = Array(qqPool.prefix(32))
        qqPool.removeFirst(tracks.count)
        await cachedMoods(tracks.map(\.id))
        return select(seed, recent: Array(heard.suffix(6)), candidates: tracks.map { ($0, [:]) },
                      metadata: [:], link: 83, limit: min(capacity, 10))
    }

    func nextBatch(pending: Int = 0) async throws -> [Track] {
        capacity = max(0, 30 - pending)
        remaining = pending
        guard capacity > 0 else { return [] }
        await cachedMoods([seed.id])
        if pending > 0 && (!checkedQQ || !qqPool.isEmpty) {
            let batch = await qqCandidates()
            if !batch.isEmpty { return batch }
        }
        if !checkedReference {
            do {
                reference = try await resolveReference()
                checkedReference = true
            } catch { try Task.checkCancellation() }
        }
        let recent = Array(heard.suffix(6).filter { eligible($0) })
        // Never pass foreign IDs to the NetEase discovery endpoints.
        let anchors: [Track] = [reference].compactMap { $0 } + heard.reversed().prefix(12).filter {
            eligible($0) && CrossPlatformTrackMatcher.originPlatform(for: $0) == .netease
        }
        if !anchors.isEmpty {
            do {
                let result = try await discover(reference ?? seed, anchors: anchors, recent: recent)
                if !result.isEmpty { return result }
            } catch { try Task.checkCancellation() }
        }
        try Task.checkCancellation()
        let artistSongs = try await artistBatch(recent)
        if !artistSongs.isEmpty { return artistSongs }
        return await qqCandidates()
    }

    // A missing recording must not block the station. Use credited artists,
    // including collaborations, without substituting another version of the seed.
    private func artistBatch(_ recent: [Track]) async throws -> [Track] {
        let names = ([seed] + Array(recent.reversed())).flatMap { $0.artists.map(\.name) }
        var seen = Set<String>()
        let artists = names.filter { !$0.isEmpty && seen.insert(PlaybackTrackMatch.key($0)).inserted }
        var responded = false
        for artist in artists.prefix(3) {
            for qq in (artistPage % 2 == 0 ? [false, true] : [true, false]) {
                try Task.checkCancellation()
                let tracks: [Track]
                do {
                    if qq {
                        tracks = try await QQMusicAuth.shared.matchingSongs(query: artist, limit: 40)
                    } else {
                        tracks = try await MusicAPI.search(artist, type: .songs, limit: 40, offset: artistPage * 40,
                                                          useActivePlatform: false, using: client).songs ?? []
                    }
                    responded = true
                } catch { continue }
                try Task.checkCancellation()
                await cachedMoods(tracks.map(\.id))
                let batch = artistCandidates(tracks, artist: artist, recent: recent)
                if !batch.isEmpty { return batch }
            }
        }
        if heard.isEmpty { checkedReference = false }
        artistPage = (artistPage + 1) % 4
        if !responded && !artists.isEmpty { checkedReference = false }
        return []
    }

    func artistCandidates(_ tracks: [Track], artist: String, recent: [Track]) -> [Track] {
        let key = PlaybackTrackMatch.key(artist)
        let matches = tracks.filter { track in
            track.artists.contains { PlaybackTrackMatch.key($0.name) == key }
        }
        return select(seed, recent: recent, candidates: matches.map { ($0, [:]) },
                      metadata: [:], link: seed.artists.isEmpty || seed.artists.contains(where: { PlaybackTrackMatch.key($0.name) == key }) ? 74 : 48, limit: min(capacity, 4))
    }

    private func discover(_ original: Track, anchors: [Track], recent: [Track]) async throws -> [Track] {
        let contextIDs = Array(anchors.prefix(7)).map(\.id)
        let fresh = anchors.filter { !explored.contains($0.id) }
        let queries = fresh.isEmpty ? Array(anchors.shuffled().prefix(3)) : Array(fresh.prefix(3))
        var failure: Error?
        for anchor in queries {
            try Task.checkCancellation()
            do {
                let page = try await catalog("/v1/discovery/simiSong", ["songid": anchor.id, "limit": 30, "offset": 0])
                let rows = page["songs"] as? [[String: Any]] ?? []
                explored.insert(anchor.id)
                let ids = rows.compactMap { $0["id"] as? Int }.filter { !offeredIDs.contains($0) && $0 != original.id }
                guard !ids.isEmpty else { continue }
                let metadata = (try? await enrich(contextIDs + ids)) ?? [:]
                try Task.checkCancellation()
                await cachedMoods(ids)
                let batch = rank(original, recent: recent, rows: rows, metadata: metadata,
                                 link: anchor.id == reference?.id ? 89 : 48)
                if !batch.isEmpty { return batch }
            } catch { failure = error }
        }
        // Refill from a different played song when a playlist pool runs out.
        for _ in 0..<min(3, anchors.count) {
            try Task.checkCancellation()
            if relatedIDs.isEmpty {
                let anchor = anchors[playlistCursor % anchors.count]
                playlistCursor += 1
                do { relatedIDs = try await cooccurrences(anchor.id) }
                catch { failure = error; continue }
            }
            relatedIDs.removeAll { offeredIDs.contains($0) || $0 == original.id }
            let ids = Array(relatedIDs.prefix(min(16, capacity)))
            guard !ids.isEmpty else { continue }
            let metadata = try await enrich(contextIDs + ids)
            try Task.checkCancellation()
            relatedIDs.removeFirst(ids.count)
            await cachedMoods(ids)
            let batch = rank(original, recent: recent, rows: ids.compactMap { metadata[$0] }, metadata: metadata, link: 48)
            if !batch.isEmpty { return batch }
        }
        if let failure { throw failure }
        return []
    }

    func rank(_ original: Track, recent: [Track], rows: [[String: Any]], metadata: [Int: [String: Any]],
                      link: Double = 89, limit: Int = 26) -> [Track] {
        let candidates: [(Track, [String: Any])] = rows.compactMap { row in
            guard let data = try? JSONSerialization.data(withJSONObject: row),
                  let track = try? JSONDecoder().decode(Track.self, from: data) else { return nil }
            return (track, row)
        }
        return select(original, recent: recent, candidates: candidates, metadata: metadata,
                      link: link, limit: min(capacity, limit))
    }

    private func select(_ original: Track, recent: [Track], candidates: [(Track, [String: Any])],
                        metadata: [Int: [String: Any]], link: Double, limit: Int) -> [Track] {
        if let info = metadata[original.id], reference?.id == original.id {
            for key in ["genre","mood","bpm","publishTime","language","vocalType"] where info[key] != nil && signals[seed.id]?[key] == nil {
                signals[seed.id, default: [:]][key] = info[key]
            }
        }
        if signals.count > 600 {
            signals = signals.filter { $0.key == seed.id || offeredIDs.contains($0.key) }
        }
        let base = profile(seed)
        cachedSeedProfile = base
        let trusted = heard.suffix(40).filter { core.contains($0.id) && eligible($0) }.suffix(8)
        func context(_ tracks: [Track]) -> [StyleProfile] {
            tracks.compactMap { profiles[$0.id]?.updating(signals[$0.id]) }
        }
        let stable = context(Array(trusted)), latest = context(recent)
        var pool: [(track: Track, profile: StyleProfile, weight: Double, link: Double, score: Double)] = []
        for (rank, candidate) in candidates.enumerated() {
            let (track, row) = candidate
            guard track.id > 0, track.id != original.id, track.id != seed.id, !track.isCloud,
                  !offeredIDs.contains(track.id) else { continue }
            let fields = row.merging(metadata[track.id] ?? [:]) { _, new in new }
            if (fields["originCoverType"] as? Int) == 2, (metadata[original.id]?["originCoverType"] as? Int) != 2 { continue }
            var tagged = fields
            if link == 48 && !relatedTags.isEmpty && CrossPlatformTrackMatcher.originPlatform(for: track) == .netease {
                let labels = relatedTags.filter { $0.0.contains(track.id) }.map { $0.1 }
                if labels.count >= 2 {
                    let common = labels.dropFirst().reduce(labels[0]) { $0.intersection($1) }
                    if tagged["genre"] == nil { tagged["genre"] = StyleProfile.genres.first { common.contains($0) } }
                    if tagged["mood"] == nil { tagged["mood"] = StyleProfile.moods.first { common.contains($0) } }
                }
            }
            let other = profile(track, tagged)
            let evidence = link == 48 && rootPlaylistIDs.contains(track.id) && CrossPlatformTrackMatcher.originPlatform(for: track) == .netease ? 84 : link
            let root = base.affinity(other, link: evidence)
            guard root >= 70, !offered.contains(other.title) else { continue }
            func average(_ group: [StyleProfile]) -> Double {
                group.isEmpty ? root : group.reduce(0.0) { $0 + $1.affinity(other, link: root) } / Double(group.count)
            }
            let score = 0.60 * root + 0.25 * average(stable) + 0.15 * average(latest)
            guard score >= 70, score >= 75 || remaining < 3, score >= 80 || remaining < 10 else { continue }
            let weight = exp((score - 75) / 7) / (1 + Double(rank) / 20)
            pool.append((track, other, weight, evidence, root))
        }
        // Sample without replacement. Artist spacing only changes ordering inside this batch.
        var result: [Track] = []
        var artists = artistSpacing
        while !pool.isEmpty && result.count < limit {
            let canSpace = pool.contains { !artists.contains($0.profile.artist) }
            let weights = pool.map { canSpace && artists.contains($0.profile.artist) ? 0.0 : $0.weight }
            var draw = Double.random(in: 0..<weights.reduce(0, +))
            let index = weights.firstIndex { draw -= $0; return draw < 0 } ?? 0
            let choice = pool.remove(at: index)
            let title = choice.profile.title
            guard !offeredIDs.contains(choice.track.id), offered.insert(title).inserted else { continue }
            profiles[choice.track.id] = choice.profile
            links[choice.track.id] = choice.link
            if choice.score >= 80 { core.insert(choice.track.id) }
            offeredIDs.insert(choice.track.id)
            recentOffers.append((choice.track.id, title))
            if recentOffers.count > 256 {
                let expired = recentOffers.removeFirst()
                offeredIDs.remove(expired.0)
                offered.remove(expired.1)
                profiles[expired.0] = nil
                links[expired.0] = nil
                signals[expired.0] = nil
                core.remove(expired.0)
            }
            result.append(choice.track.preferringActiveOfficial(false))
            artists = Array((artists + [choice.profile.artist]).suffix(5))
            artistSpacing = artists
        }
        return result
    }
}

struct StyleProfile {
    let title, artist, version, genre, language, voice, script, arrangement: String
    var mood: String
    var bpm, energy: Double
    let year: Double
    static let genres = ["流行","摇滚","民谣","电子","说唱","古典","爵士","乡村","古风"]
    static let moods = ["伤感","怀旧","治愈","快乐","兴奋","安静","抒情","浪漫","思念"]

    // Require two distinct cues. Ambiguous or instrumental lyrics carry no vote.
    static func lyricMood(_ text: String) -> String? {
        let groups = [
            ("伤感", ["遗憾","失去","眼泪","悲伤","分手","心痛","难过","孤独","寂寞","泪水","goodbye","tears","broken heart"]),
            ("思念", ["想念","思念","回忆","从前","曾经","往事","怀念","想你","miss you","memories"]),
            ("快乐", ["快乐","开心","欢笑","微笑","幸福","甜蜜","happy","sunshine"]),
            ("兴奋", ["狂欢","派对","舞池","跳舞","摇摆","沸腾","party","dance"])
        ]
        let input = String(text.prefix(8000)).lowercased()
        var best = 1, result: String?
        for (mood, cues) in groups {
            let count = cues.filter { input.contains($0) }.count
            if count > best { result = mood; best = count }
            else if count == best { result = nil }
        }
        return result
    }

    func updating(_ signals: [String: Any]?) -> Self {
        var value = self
        if let v = signals?["mood"] as? String { value.mood = v }
        if let v = signals?["bpm"] as? Double { value.bpm = v }
        if let v = signals?["energy"] as? Double { value.energy = v }
        return value
    }

    static func edition(_ title: String) -> String {
        let text = title.lowercased()
        let patterns = [#"\b(?:dj|remix|mix)\b|混音|电音版"#, #"\blive\b|现场|演唱会"#,
                        #"\bcover\b|翻唱|翻自"#, #"伴奏|纯音乐|\binstrumental\b"#,
                        #"加速|变速|倍速|sped up|slowed|慢速版"#]
        return patterns.indices.filter { text.range(of: patterns[$0], options: .regularExpression) != nil }
            .map { String($0) }.joined()
    }

    init(_ track: Track, _ fields: [String: Any]) {
        let album = (fields["al"] ?? fields["album"]) as? [String: Any] ?? [:]
        func tag(_ keys: String...) -> String {
            for key in keys {
                if let value = (fields[key] ?? album[key]) as? String, !value.isEmpty { return value.lowercased() }
            }
            return ""
        }
        func number(_ key: String) -> Double {
            let value = fields[key] ?? album[key]
            return (value as? NSNumber)?.doubleValue ?? Double(value as? String ?? "") ?? 0
        }
        title = PlaybackTrackMatch.strippedTitle(track.name).lowercased()
            .replacingOccurrences(of: #"[\s\p{P}\p{S}]+"#, with: "", options: .regularExpression)
        artist = PlaybackTrackMatch.key(track.artists.first?.name ?? "")
        version = Self.edition(track.name)
        genre = tag("genre", "style")
        mood = tag("mood", "emotion")
        language = tag("language", "lang")
        voice = tag("vocalType", "voiceType")
        arrangement = tag("instrumentation", "arrangement", "instrument")
        energy = number("energy")
        bpm = number("bpm")
        let date = number("publishTime")
        year = date > 0 ? 1970 + date / 31_556_952_000 : number("year")
        let text = track.name + track.artistNames
        script = ["[ぁ-ヿ]", "[가-힣]", "[一-鿿]", "[a-zA-Z]"].first {
            text.range(of: $0, options: .regularExpression) != nil
        } ?? ""
    }

    // The link is evidence about the original recording, never the rank of a neighbour.
    func affinity(_ other: StyleProfile, link: Double) -> Double {
        guard !other.title.isEmpty, other.title != title, other.version == version else { return 0 }
        let calm = ["伤感","思念","怀旧","安静","抒情","sad","calm"]
        let lively = ["兴奋","快乐","激昂","happy","energetic"]
        if (calm.contains(mood) && lively.contains(other.mood)) ||
           (lively.contains(mood) && calm.contains(other.mood)) { return 0 }
        if bpm > 0, other.bpm > 0, energy > 0, other.energy > 0,
           abs(bpm - other.bpm) >= 40, abs(energy - other.energy) >= 0.35 { return 0 }
        var sum = 32 * link, total = 32.0, musical = 0.0
        func add(_ points: Double, _ match: Double, style: Bool = false) {
            sum += points * max(0, min(100, match))
            total += points
            if style { musical += points }
        }
        if !genre.isEmpty && !other.genre.isEmpty { add(25, genre == other.genre ? 100 : 5, style: true) }
        if !mood.isEmpty && !other.mood.isEmpty {
            let close = (calm.contains(mood) && calm.contains(other.mood)) || (lively.contains(mood) && lively.contains(other.mood))
            add(20, mood == other.mood ? 100 : close ? 85 : 35, style: true)
        }
        if bpm > 0 && other.bpm > 0 { add(15, 100 - abs(bpm - other.bpm) * 2.5, style: true) }
        if energy > 0 && other.energy > 0 { add(10, 100 - abs(energy - other.energy) * 200, style: true) }
        if !arrangement.isEmpty && !other.arrangement.isEmpty { add(10, arrangement == other.arrangement ? 100 : 25, style: true) }
        if !language.isEmpty && !other.language.isEmpty { add(10, language == other.language ? 100 : 10) }
        else if !script.isEmpty && !other.script.isEmpty { add(3, script == other.script ? 85 : 25) }
        if year > 0 && other.year > 0 { add(5, 100 - abs(year - other.year) * 4) }
        if !voice.isEmpty && !other.voice.isEmpty { add(5, voice == other.voice ? 100 : 35) }
        // An expansion needs at least two musical dimensions. A broad genre
        // like "pop" alone must never qualify a neighbour of a neighbour.
        if link < 70 && musical < 30 { return 0 }
        return sum / total
    }
}
