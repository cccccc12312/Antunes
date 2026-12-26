import Foundation

/// Local checkpoints write one complete session. Pre-session files are read only
/// for migration; their queue is never written alongside the current format.
struct PlaybackState: Codable {
    let session: PlaybackSession?
    let recentContexts: [PlayContext]?
    let legacy: Legacy?
    // 只随本机队列恢复，不把有限次数同步成其他设备上的无限循环。
    let repeatPassesLeft: Int?

    struct Legacy: Decodable {
        let queue: [Track]
        let currentID: Int?
        let shuffle: Bool
        let queueOrder: String?
    }

    init(session: PlaybackSession?, recentContexts: [PlayContext], repeatPassesLeft: Int = 0) {
        self.session = session
        self.repeatPassesLeft = repeatPassesLeft > 0 ? repeatPassesLeft : nil
        self.recentContexts = recentContexts
        legacy = nil
    }

    private enum CodingKeys: String, CodingKey {
        case session, recentContexts, queue, repeatPassesLeft
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repeatPassesLeft = try container.decodeIfPresent(Int.self, forKey: .repeatPassesLeft)
        session = try container.decodeIfPresent(PlaybackSession.self, forKey: .session)
        recentContexts = try container.decodeIfPresent([PlayContext].self, forKey: .recentContexts)
        legacy = session == nil && container.contains(.queue) ? try Legacy(from: decoder) : nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(repeatPassesLeft, forKey: .repeatPassesLeft)
        try container.encodeIfPresent(session, forKey: .session)
        try container.encodeIfPresent(recentContexts, forKey: .recentContexts)
    }
}
