import Foundation

struct AccountSnapshot: Codable {
    let authenticationFingerprint: String
    let profile: UserProfile
    let likedTrackIDs: Set<Int>
    let playlists: [PlaylistSummary]
    let savedAt: Date

    func matches(fingerprint: String?) -> Bool { fingerprint != nil && fingerprint == authenticationFingerprint }
}

struct AccountSnapshotStorage {
    static let shared = AccountSnapshotStorage(url: KumonePaths.applicationSupport.appendingPathComponent("account-snapshot.json"))
    let url: URL

    static func netease(_ userID: Int) -> AccountSnapshotStorage {
        AccountSnapshotStorage(url: KumonePaths.applicationSupport
            .appendingPathComponent("netease-snapshots/\(userID).json"))
    }

    func library(for userID: Int) -> AccountSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(AccountSnapshot.self, from: data),
              snapshot.profile.userId == userID else { return nil }
        return snapshot
    }

    static func forExtraAccount(_ accountID: String) -> AccountSnapshotStorage {
        let safe = accountID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let dir = KumonePaths.applicationSupport.appendingPathComponent("extra-snapshots", isDirectory: true)
        return AccountSnapshotStorage(url: dir.appendingPathComponent("\(safe).json"))
    }

    func load(fingerprint: String?) -> AccountSnapshot? {
        guard let data = try? Data(contentsOf: url), let snapshot = try? JSONDecoder().decode(AccountSnapshot.self, from: data),
              snapshot.matches(fingerprint: fingerprint) else { return nil }
        return snapshot
    }

    func save(_ snapshot: AccountSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
    }

    func clear() { try? FileManager.default.removeItem(at: url) }
}
