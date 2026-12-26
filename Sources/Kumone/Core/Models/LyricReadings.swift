import Foundation
import JavaScriptCore

/// One isolated offline dictionary context for both decks. Never evaluate lyric text as code.
actor LyricReadings {
    static let shared = LyricReadings()
    private lazy var context: JSContext? = JSContext()
    private var loaded = Set<String>()

    private func load(_ name: String) -> Bool {
        if loaded.contains(name) { return true }
        guard let context,
              let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "LyricReadings"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { return false }
        context.exception = nil
        context.evaluateScript(script)
        guard context.exception == nil else { return false }
        loaded.insert(name)
        return true
    }

    func supplement(_ lyrics: ParsedLyrics, hint: String, forceYue: Bool, durationMS: Int = 0) -> ParsedLyrics {
        let texts = lyrics.lines.map(\.text)
        guard !texts.isEmpty else { return lyrics }
        let plan: [String]
        if load("lyric-readings"), let context,
           let kinds = context.objectForKeyedSubscript("lyricReadingPlan")?
            .call(withArguments: [texts, hint, forceYue])?.toArray() as? [String],
           kinds.count == texts.count {
            plan = kinds
        } else {
            // The existing native Japanese reader works without the bundled dictionaries.
            let japanese = RomajiTranscriber.isJapanese(texts)
            plan = texts.map { japanese || RomajiTranscriber.containsKana($0) ? "ja" : "" }
        }
        let convert = context?.objectForKeyedSubscript("lyricReading")
        var result = lyrics
        // 普通话中文不提供注音；仅日语/韩语/粤语/闽南语自动生成注音。
        result.canRequestJyutping = false
        var cache = [String: String]()
        for i in texts.indices {
            guard !Task.isCancelled else { return lyrics }
            let language = plan[i]
            let text = texts[i]
            if language == "ja" {
                if result.lines[i].romaji == nil {
                    result.lines[i].romaji = RomajiTranscriber.transcribe(text)
                }
                result.lines[i].furigana = Furigana.segments(for: text)
                continue
            }
            let dictName: String? = switch language {
            case "ko": "koroman"
            case "yue": "jyutping"
            case "nan": "tailo"
            default: nil
            }
            guard result.lines[i].romaji == nil, let convert,
                  let dictName, load(dictName) else { continue }
            if let reading = cache[text] {
                result.lines[i].romaji = reading
            } else if let value = convert.call(withArguments: [text, language]),
                      value.isString, let reading = value.toString(), !reading.isEmpty {
                cache[text] = reading
                result.lines[i].romaji = reading
            }
        }
        if !Task.isCancelled && texts.count >= 6 && load("chorus") {
            let times = lyrics.lines.map { Int(($0.time * 1000).rounded()) }
            if let rows = context?.objectForKeyedSubscript("estimateLyricChorus")?
                .call(withArguments: [texts, times, durationMS])?.toArray() as? [[String: NSNumber]] {
                result.estimatedChorus = rows.compactMap { row in
                    guard let start = row["startTime"], let end = row["endTime"] else { return nil }
                    return ChorusSegment(startTime: start.doubleValue / 1000, endTime: end.doubleValue / 1000)
                }
            }
        }
        result.hasLocalReadings = result.lines != lyrics.lines
        return result
    }
}
