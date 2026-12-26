import Foundation
import Testing
@testable import KumoneCore

@Suite struct LyricReadingsTests {
    @Test func mixedReadingsPreservePlatformTiming() async throws {
        let json = #"""
        {"lrc":{"lyric":"[00:00.00]こんにちは\n[00:00.40]한국어\n[00:00.80]我哋今日好開心\n[00:01.20]東京へ行く\n[00:01.60]Hello\n[00:02.00]안녕"},
         "romalrc":{"lyric":"[00:01.20]old\n[00:02.00]provided"},
         "yromalrc":{"lyric":"[1200,350](1200,350,0)timed"}}
        """#
        let parsed = LyricsParser.parse(try JSONDecoder().decode(LyricResponse.self, from: Data(json.utf8)))
        let result = await LyricReadings.shared.supplement(parsed, hint: "", forceYue: false)
        #expect(result.lines.map(\.time) == parsed.lines.map(\.time))
        #expect(result.lines.map(\.words) == parsed.lines.map(\.words))
        let readings = result.lines.map(\.romaji)
        try #require(readings.count == 6)
        #expect(readings[0] != nil)
        #expect(readings[1] == "hangugeo")
        #expect(readings[2] == "ngo5 dei6 gam1 jat6 hou2 hoi1 sam1")
        #expect(readings[3] == "timed")
        #expect(readings[4] == nil)
        #expect(readings[5] == "provided")
    }

    @Test func mandarinSkipsAnnotationWhileCantoneseAndMinnanAnnotate() async throws {
        let mandarinJSON = #"{"lrc":{"lyric":"[00:00]你好\n[00:02]今天天气不错"}}"#
        let mandarinParsed = LyricsParser.parse(try JSONDecoder().decode(LyricResponse.self, from: Data(mandarinJSON.utf8)))
        let mandarin = await LyricReadings.shared.supplement(mandarinParsed, hint: "", forceYue: false)
        #expect(!mandarin.canRequestJyutping)
        #expect(mandarin.lines.allSatisfy { $0.romaji == nil && $0.furigana == nil })

        let cantoneseTagged = await LyricReadings.shared.supplement(mandarinParsed, hint: "粤语版", forceYue: false)
        #expect(cantoneseTagged.lines.first?.romaji == "nei5 hou2")

        let minnanJSON = #"{"lrc":{"lyric":"[00:00]月娘啊听我讲\n[00:02]咱的梦"}}"#
        let minnanParsed = LyricsParser.parse(try JSONDecoder().decode(LyricResponse.self, from: Data(minnanJSON.utf8)))
        let minnan = await LyricReadings.shared.supplement(minnanParsed, hint: "", forceYue: false)
        #expect(minnan.lines[0].romaji != nil)
        #expect(minnan.lines[1].romaji != nil)

        let minnanTagged = await LyricReadings.shared.supplement(mandarinParsed, hint: "闽南语", forceYue: false)
        #expect(minnanTagged.lines.first?.romaji != nil)
    }
}
