import Foundation
import Testing
@testable import KumoneCore

struct SimilarStyleRadioTests {
    private func song(_ id: Int, _ name: String) throws -> Track {
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "name": name])
        return try JSONDecoder().decode(Track.self, from: data)
    }

    @Test func stationKeepsOriginalAcrossBothStorageFormats() throws {
        let seed = try song(1, "后来")
        let now = try song(2, "遇见")
        let inserted = try song(3, "插队歌曲")
        let session = PlaybackSession(accountID: nil, queue: [], orderedQueue: [], currentIndex: -1,
                                      currentTrack: now, playNext: [inserted], source: .none,
                                      repeatMode: RepeatMode.all.rawValue, shuffled: false, automaticOrder: false,
                                      isFM: true, progress: 12, styleSeed: seed)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let full = try decoder.decode(PlaybackSession.self, from: encoder.encode(session))
        let queue = try decoder.decode(PlaybackQueueSnapshot.self, from: encoder.encode(PlaybackQueueSnapshot(session)))
        let restored = try PlaybackCheckpoint(session, queueRevision: UUID()).session(using: queue)
        for value in [full, restored] {
            #expect(value.styleSeed?.id == seed.id)
            #expect(value.currentTrack.id == now.id)
            #expect(value.playNext.first?.id == inserted.id)
        }
    }

    @Test func filtersDuplicatesAndEditions() throws {
        let seed = StyleProfile(try song(1, "后来"), [:])
        for name in ["后来（专辑版）", "遇见 (Live)", "遇见 (Remix)", "遇见（伴奏）", "遇见（翻唱）"] {
            let other = StyleProfile(try song(2, name), [:])
            #expect(seed.affinity(other, link: 89) == 0)
        }
    }

    @Test func prefersMatchingMetadataButAcceptsMissingFields() throws {
        let fields: [String: Any] = ["genre": "流行", "mood": "抒情", "bpm": 75, "language": "国语"]
        let seed = StyleProfile(try song(1, "后来"), fields)
        let candidate = try song(2, "遇见")
        let match = StyleProfile(candidate, fields)
        let unknown = StyleProfile(candidate, [:])
        let different = StyleProfile(candidate, ["genre": "摇滚", "mood": "激昂", "bpm": 150])
        let neutral = seed.affinity(unknown, link: 89)
        let high = seed.affinity(match, link: 89)
        let low = seed.affinity(different, link: 89)
        #expect(high > neutral && neutral >= 70 && low < 70)
    }

    @Test @MainActor func onlyPlayedRecommendationsExpandTheStation() throws {
        let seed = try song(1, "原曲").preferringActiveOfficial(true)
        let station = SimilarStyleRadio(seed: seed)
        let rows: [[String: Any]] = [
            ["id": 2, "name": "推荐甲", "preferActiveOfficial": true],
            ["id": 3, "name": "推荐乙"]
        ]
        let batch = station.rank(seed, recent: [], rows: rows, metadata: [:])
        #expect(batch.count == 2)
        #expect(batch.allSatisfy { !$0.preferActiveOfficial })
        station.didPlay(seed)
        station.didPlay(try song(4, "其它歌曲"))
        #expect(station.heard.isEmpty)
        let first = try #require(batch.first)
        station.didPlay(first)
        station.didPlay(first)
        #expect(station.heard.map(\.id) == [first.id])
        #expect(station.rank(seed, recent: station.heard, rows: rows, metadata: [:]).isEmpty)
        #expect(station.replay(excluding: [first.id])?.id == seed.id)
        #expect(station.replay(excluding: [seed.id])?.id == first.id)
        #expect(station.replay(excluding: [seed.id, first.id]) == nil)
        let next = SimilarStyleRadio(seed: seed)
        #expect(next.heard.isEmpty)
    }

    @Test @MainActor func missingRecordingUsesCreditedArtistsAndCanExpandAgain() throws {
        func recording(_ id: Int, _ name: String, _ artists: [String]) throws -> Track {
            let row: [String: Any] = ["id": id, "name": name, "ar": artists.map { ["name": $0] }]
            return try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let seed = try recording(1, "那天下雨了", ["周杰伦"])
        let station = SimilarStyleRadio(seed: seed)
        let candidates = try [
            recording(2, "那天下雨了", ["周杰伦"]),
            recording(3, "同名致敬", ["其他歌手"]),
            recording(4, "屋顶", ["温岚", "周杰伦"]),
            recording(5, "屋顶 (Live)", ["周杰伦"])
        ]
        let batch = station.artistCandidates(candidates, artist: "周杰伦", recent: [])
        #expect(batch.map(\.id) == [4])
        let bridge = try #require(batch.first)
        station.didPlay(bridge)
        let next = station.rank(seed, recent: station.heard,
                                rows: [["id": 6, "name": "笔记"]], metadata: [:])
        #expect(next.map(\.id) == [6])
        #expect(station.artistCandidates(candidates, artist: "周杰伦", recent: station.heard).isEmpty)
    }

    @Test @MainActor func smallBatchesDoNotDiscardRemainingCandidates() throws {
        let station = SimilarStyleRadio(seed: try song(1, "原曲"))
        let tracks = try (2...10).map { id -> Track in
            let row: [String: Any] = ["id": id, "name": "作品\(id)", "ar": [["name": "歌手"]]]
            return try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let batches = (0...2).map { _ in station.artistCandidates(tracks, artist: "歌手", recent: []) }
        #expect(batches.map(\.count) == [4, 4, 1])
        #expect(Set(batches.flatMap { $0 }.map(\.id)).count == 9)
    }

    @Test func moodRequiresDistinctUnambiguousCues() {
        #expect(StyleProfile.lyricMood("思念 思念 思念") == nil)
        #expect(StyleProfile.lyricMood("回忆 想念 往事") == "思念")
        #expect(StyleProfile.lyricMood("想念 回忆 跳舞 派对") == nil)
    }

    @Test @MainActor func aRecommendationChainCannotBecomeItsOwnReference() throws {
        let seed = try song(1, "起点")
        let station = SimilarStyleRadio(seed: seed)
        station.observeLyrics("回忆 想念 往事", id: 1)
        station.observeAudio(id: 1, bpm: 75, energy: 0.32)
        for id in 2...125 {
            let matching: [String: Any] = ["id": id, "name": "相似作品\(id)", "mood": "思念", "bpm": 78, "energy": 0.35]
            let conflict: [String: Any] = ["id": id + 500, "name": "偏离作品\(id)", "mood": "兴奋", "bpm": 150, "energy": 0.9]
            let recent = Array(station.heard.suffix(6))
            let batch = station.rank(seed, recent: recent, rows: [matching, conflict], metadata: [:], link: 48)
            #expect(batch.map(\.id) == [id])
            station.didPlay(try #require(batch.first))
        }
        #expect(station.heard.count == 120)
        #expect(station.seed.id == 1)
        let replay = try #require(station.replay(excluding: [125]))
        #expect(replay.id < 26)
        let unsupported = station.rank(seed, recent: station.heard, rows: [["id": 800, "name": "无依据"]], metadata: [:], link: 48)
        #expect(unsupported.isEmpty)
    }

    @Test @MainActor func laterAnalysisCanDisqualifyAQueuedTrack() throws {
        let seed = try song(1, "原曲")
        let station = SimilarStyleRadio(seed: seed)
        let batch = station.rank(seed, recent: [], rows: [["id": 2, "name": "原始推荐"]], metadata: [:])
        let candidate = try #require(batch.first)
        #expect(station.eligible(candidate))
        station.observeAudio(id: seed.id, bpm: 80, energy: 0.25)
        station.observeAudio(id: candidate.id, bpm: 145, energy: 0.95)
        #expect(!station.eligible(candidate))
    }
}
