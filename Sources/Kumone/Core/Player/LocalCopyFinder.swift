import Foundation

/// 先查同编号下载，再按歌名、歌手和时长跨平台匹配。音质为空时按本地档位从高到低选取。
enum LocalCopyFinder {
    static func lease(for track: Track, quality: AudioQuality?, accountScope: String?) async -> OfflinePlaybackLease? {
        guard !track.isCloud else { return nil }
        let owners = (try? await OfflineStore.shared.metadataTrackIDs()) ?? [:]
        guard !owners.isEmpty else { return nil }

        // 1. 同一首歌在本平台/别的账号下过：编号相同，先本账号后其它。
        for scope in orderedScopes(owners.keys, current: accountScope) where owners[scope]?.contains(track.id) == true {
            if let lease = try? await OfflineStore.shared.acquire(
                accountScope: scope, trackID: track.id, preferredQuality: quality?.rawValue,
                allowLowerQuality: quality == nil, sameLevelOnly: quality != nil) {
                return lease
            }
        }

        // 2. 跨平台：编号不同，按歌名/歌手/时长找到同一首，再检查文件。
        for scope in orderedScopes(owners.keys, current: accountScope) {
            for id in owners[scope] ?? [] where id != track.id {
                guard let stored = await OfflineMetadataStore.shared.track(id: id, scope: scope),
                      PlaybackTrackMatch.matches(track, stored) else { continue }
                if let lease = try? await OfflineStore.shared.acquire(
                    accountScope: scope, trackID: id, preferredQuality: quality?.rawValue,
                    allowLowerQuality: quality == nil, sameLevelOnly: quality != nil, matchingDuration: track.duration) {
                    return lease
                }
            }
        }
        return nil
    }

    private static func orderedScopes(_ scopes: some Sequence<String>, current: String?) -> [String] {
        scopes.sorted { lhs, rhs in
            if (lhs == current) != (rhs == current) { return lhs == current }
            return lhs < rhs
        }
    }
}
