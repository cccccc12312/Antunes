import Combine
import Foundation

/// A track stored inside a user-created local aggregated playlist, preserving cross-platform origin.
struct LocalPlaylistEntry: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let originPlatform: MusicPlatform
    let track: Track
    let qqMid: String?
    let qqMediaMid: String?
    let addedAt: Date

    @MainActor
    static func capture(track: Track) -> LocalPlaylistEntry {
        let origin = CrossPlatformTrackMatcher.originPlatform(for: track)
        var meta: QQMusicAuth.TrackMeta?
        if origin == .qq {
            meta = QQMusicAuth.shared.trackMeta(for: track.id)
        }
        let key = "\(origin.rawValue):\(track.id):\(meta?.mid ?? "")"
        return LocalPlaylistEntry(
            id: key,
            originPlatform: origin,
            track: track,
            qqMid: meta?.mid,
            qqMediaMid: meta?.mediaMid,
            addedAt: Date()
        )
    }

    @MainActor
    func hydratePlaybackMetadata() {
        if originPlatform == .qq, let qqMid, !qqMid.isEmpty {
            QQMusicAuth.shared.registerTrack(id: track.id, mid: qqMid, mediaMid: qqMediaMid ?? qqMid)
        }
    }
}

struct LocalPlaylist: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var name: String
    var description: String
    var createdAt: Date
    var updatedAt: Date
    var deleted: Bool
    var entries: [LocalPlaylistEntry]
    // 旧歌单缺少这些字段时仍使用曲目封面，并留在本地聚合分组。
    var inCreated: Bool?
    var coverJPEG: Data?
    var coverRevision: UUID?
    // Absent on pre-merge snapshots. Retain removals so offline copies cannot
    // bring a deleted entry back. A newer explicit re-add wins.
    var removedAt: [String: Date]?
    var detailsUpdatedAt: Date?

    var automaticCoverURL: URL? {
        entries.lazy.compactMap { $0.track.album.picUrl?.resizedImageURL(800) }.first
    }

    var activeTracks: [Track] { entries.map(\.track) }
    var coverURL: URL? {
        guard let coverJPEG, let coverRevision else { return automaticCoverURL }
        let dir = KumonePaths.imageCache.appendingPathComponent("LocalPlaylistCovers", isDirectory: true)
        let url = dir.appendingPathComponent(coverRevision.uuidString + ".jpg")
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try coverJPEG.write(to: url, options: .atomic)
            } catch { return automaticCoverURL }
        }
        return url
    }
}

/// Manages local cross-platform aggregated playlists with iCloud Drive sync support via SyncService.
@MainActor
final class LocalPlaylistStore: ObservableObject {
    static let shared = LocalPlaylistStore()

    private(set) var revision: UInt64 = 0
    @Published private(set) var allPlaylists: [LocalPlaylist] = [] {
        didSet { revision &+= 1 }
    }
    let syncChanges = PassthroughSubject<Void, Never>()

    var playlists: [LocalPlaylist] {
        allPlaylists.filter { !$0.deleted }
    }

    private let fileURL: URL
    private var unreadable = false

    private init() {
        let dir = KumonePaths.applicationSupport
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("local-playlists.v1.json")
        load()
    }

    private func load() {
        do {
            let data = try Data(contentsOf: fileURL)
            allPlaylists = try JSONDecoder().decode([LocalPlaylist].self, from: data)
            hydrateAllTracks()
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            // Never replace an unreadable library with a new empty snapshot.
            unreadable = true
        }
    }

    private func commit(_ updated: [LocalPlaylist], notifySync: Bool = true) throws {
        guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
        try JSONEncoder().encode(updated).write(to: fileURL, options: .atomic)
        allPlaylists = updated
        if notifySync { syncChanges.send(()) }
    }

    @discardableResult
    private func save(_ updated: [LocalPlaylist]) -> Bool {
        do {
            try commit(updated)
            return true
        } catch {
            ToastCenter.shared.show("本地歌单保存失败，请检查存储空间和文件权限")
            return false
        }
    }

    private func hydrateAllTracks() {
        for playlist in allPlaylists where !playlist.deleted {
            for entry in playlist.entries {
                entry.hydratePlaybackMetadata()
            }
        }
    }

    func playlist(id: String) -> LocalPlaylist? {
        allPlaylists.first { $0.id == id && !$0.deleted }
    }

    @discardableResult
    func createPlaylist(name: String, description: String = "", initialTracks: [Track] = []) -> LocalPlaylist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        let entries = deduplicatedEntries(for: initialTracks)
        let created = LocalPlaylist(
            id: UUID().uuidString,
            name: trimmed.isEmpty ? "本地聚合歌单" : trimmed,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: now,
            updatedAt: now,
            deleted: false,
            entries: entries, removedAt: [:], detailsUpdatedAt: now
        )
        return save([created] + allPlaylists) ? created : nil
    }

    func renamePlaylist(id: String, name: String, description: String? = nil) {
        var updated = allPlaylists
        guard let idx = allPlaylists.firstIndex(where: { $0.id == id && !$0.deleted }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updated[idx].name = trimmed
        if let description {
            updated[idx].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        updated[idx].updatedAt = Date()
        updated[idx].detailsUpdatedAt = updated[idx].updatedAt
        if updated[idx].removedAt == nil { updated[idx].removedAt = [:] }
        save(updated)
    }

    func updateDetails(id: String, name: String, description: String, jpeg: Data?, inCreated: Bool) throws {
        guard let index = allPlaylists.firstIndex(where: { $0.id == id && !$0.deleted }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var updated = allPlaylists
        updated[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].inCreated = inCreated
        if jpeg != updated[index].coverJPEG {
            updated[index].coverJPEG = jpeg
            updated[index].coverRevision = jpeg == nil ? nil : UUID()
        }
        updated[index].updatedAt = Date()
        updated[index].detailsUpdatedAt = updated[index].updatedAt
        if updated[index].removedAt == nil { updated[index].removedAt = [:] }
        try commit(updated)
    }

    func setInCreated(id: String, inCreated: Bool) -> Bool {
        var updated = allPlaylists
        guard let index = allPlaylists.firstIndex(where: { $0.id == id && !$0.deleted }) else { return false }
        guard updated[index].inCreated != inCreated else { return true }
        updated[index].inCreated = inCreated
        updated[index].updatedAt = Date()
        updated[index].detailsUpdatedAt = updated[index].updatedAt
        if updated[index].removedAt == nil { updated[index].removedAt = [:] }
        return save(updated)
    }

    func deletePlaylist(id: String) -> Bool {
        var updated = allPlaylists
        guard let idx = allPlaylists.firstIndex(where: { $0.id == id && !$0.deleted }) else { return false }
        updated[idx].deleted = true
        updated[idx].coverJPEG = nil
        updated[idx].coverRevision = nil
        updated[idx].entries = []
        updated[idx].updatedAt = Date()
        updated[idx].detailsUpdatedAt = updated[idx].updatedAt
        if updated[idx].removedAt == nil { updated[idx].removedAt = [:] }
        return save(updated)
    }

    func addTracks(_ tracks: [Track], to playlistID: String) -> Bool {
        var updated = allPlaylists
        guard let idx = allPlaylists.firstIndex(where: { $0.id == playlistID && !$0.deleted }) else { return false }
        var existingIDs = Set(updated[idx].entries.map(\.id))
        var appended = false
        for track in tracks {
            let entry = LocalPlaylistEntry.capture(track: track)
            if existingIDs.insert(entry.id).inserted {
                updated[idx].entries.append(entry)
                appended = true
            }
        }
        guard appended else { return true }
        let now = Date()
        updated[idx].detailsUpdatedAt = allPlaylists[idx].detailsUpdatedAt ?? allPlaylists[idx].updatedAt
        updated[idx].updatedAt = now
        if updated[idx].removedAt == nil { updated[idx].removedAt = [:] }
        return save(updated)
    }

    func removeEntry(id entryID: String, from playlistID: String) {
        var updated = allPlaylists
        guard let idx = allPlaylists.firstIndex(where: { $0.id == playlistID && !$0.deleted }) else { return }
        let before = updated[idx].entries.count
        updated[idx].entries.removeAll { $0.id == entryID }
        guard updated[idx].entries.count != before else { return }
        let now = Date()
        updated[idx].detailsUpdatedAt = allPlaylists[idx].detailsUpdatedAt ?? allPlaylists[idx].updatedAt
        updated[idx].updatedAt = now
        updated[idx].removedAt = (updated[idx].removedAt ?? [:]).merging([entryID: now], uniquingKeysWith: max)
        save(updated)
    }

    func exportForSync() throws -> [LocalPlaylist] {
        guard !unreadable else { throw CocoaError(.fileReadCorruptFile) }
        return allPlaylists
    }

    func mergeRemote(_ remoteBatches: [[LocalPlaylist]]) throws {
        var byID = Dictionary(allPlaylists.map { ($0.id, $0) }, uniquingKeysWith: LocalPlaylist.merging)
        for incoming in remoteBatches.joined() {
            byID[incoming.id] = byID[incoming.id].map { LocalPlaylist.merging($0, incoming) } ?? incoming
        }
        let updated = byID.values.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
        guard updated != allPlaylists else { return }
        try commit(updated, notifySync: false)
        hydrateAllTracks()
    }

    private func deduplicatedEntries(for tracks: [Track]) -> [LocalPlaylistEntry] {
        var seen = Set<String>()
        var out: [LocalPlaylistEntry] = []
        for t in tracks {
            let entry = LocalPlaylistEntry.capture(track: t)
            if seen.insert(entry.id).inserted {
                out.append(entry)
            }
        }
        return out
    }
}
