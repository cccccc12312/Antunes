import Foundation

/// Buttons that can be shown in the bottom action row of the compact player.
/// Ordering here is the default order used when filling a short saved selection.
enum PlayerBottomAction: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case lyrics
    case comments
    case queue
    case source
    case playNext
    case addToPlaylist
    case soundEffects
    case playMode
    case sleep
    case download

    var id: String { rawValue }

    static let defaultOrder: [PlayerBottomAction] = [.lyrics, .comments, .queue]
    static let minimumCount = 2
    static let maximumCount = 5

    var title: String {
        switch self {
        case .lyrics: return String(localized: "歌词显示", bundle: AppLanguage.bundle)
        case .comments: return String(localized: "查看评论", bundle: AppLanguage.bundle)
        case .queue: return String(localized: "播放列表", bundle: AppLanguage.bundle)
        case .source: return String(localized: "播放来源", bundle: AppLanguage.bundle)
        case .playNext: return String(localized: "下一首播放", bundle: AppLanguage.bundle)
        case .addToPlaylist: return String(localized: "加入歌单", bundle: AppLanguage.bundle)
        case .soundEffects: return String(localized: "音效", bundle: AppLanguage.bundle)
        case .playMode: return String(localized: "播放方式", bundle: AppLanguage.bundle)
        case .sleep: return String(localized: "定时睡眠", bundle: AppLanguage.bundle)
        case .download: return String(localized: "下载", bundle: AppLanguage.bundle)
        }
    }

    var systemImage: String {
        switch self {
        case .lyrics: return "quote.bubble"
        case .comments: return "text.bubble"
        case .queue: return "list.bullet"
        case .source: return "antenna.radiowaves.left.and.right"
        case .playNext: return "text.line.first.and.arrowtriangle.forward"
        case .addToPlaylist: return "music.note.list"
        case .soundEffects: return "waveform"
        case .playMode: return "repeat"
        case .sleep: return "timer"
        case .download: return "arrow.down.circle"
        }
    }

    /// Keeps the user's order, drops unknown/duplicate entries, default-fills a
    /// missing selection and enforces the 2...5 button range.
    static func normalize(_ rawValues: [String]) -> [PlayerBottomAction] {
        var result: [PlayerBottomAction] = []
        for raw in rawValues {
            guard let action = PlayerBottomAction(rawValue: raw), !result.contains(action) else { continue }
            result.append(action)
        }
        if result.isEmpty { return defaultOrder }
        for action in defaultOrder where result.count < minimumCount && !result.contains(action) {
            result.append(action)
        }
        for action in allCases where result.count < minimumCount && !result.contains(action) {
            result.append(action)
        }
        if result.count > maximumCount { result = Array(result.prefix(maximumCount)) }
        return result
    }
}
