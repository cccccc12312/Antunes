import Foundation
import Testing
@testable import KumoneCore

@Suite struct ChorusServiceTests {
    @Test func canonicalHashAndNumericStrings() {
        let body = #"{"status":1,"data":[{"start_time":"","end_time":""},{"hash":"canonical","start_time":"76700","end_time":"137000"}]}"#
        let data = Data(body.utf8)
        #expect(ChorusService.parseKugou(data, durationMS: 200000) == [ChorusSegment(startTime: 76.7, endTime: 137)])
        #expect(ChorusService.parseKugou(data, durationMS: 120000).isEmpty)
    }

    @Test func repeatedPassageFallback() async throws {
        let body = #"{"lrc":{"lyric":"[00:18][01:18]第一行测试\n[00:22][01:22]第二行测试\n[00:26][01:26]第三行测试"}}"#
        let parsed = LyricsParser.parse(try JSONDecoder().decode(LyricResponse.self, from: Data(body.utf8)))
        let result = await LyricReadings.shared.supplement(parsed, hint: "", forceYue: false, durationMS: 100000)
        #expect(result.estimatedChorus.map(\.startTime) == [18, 78])
    }
}
