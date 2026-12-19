import Combine
import Foundation

@MainActor
final class PlaylistContent: ObservableObject {
    let playlistID: Int
    private let sourcePlatform: MusicPlatform?
    private let savedOwnerScope: String?
    @Published var detail: PlaylistDetail?
    @Published var tracks: [Track] = [] {
        didSet { refreshOrderedTracks() }
    }
    @Published var sortOrder: PlaylistTrackSort = .addedNewestFirst {
        didSet { refreshOrderedTracks() }
    }
    private var manualOrder: [Int] = []
    private(set) var orderedTracks: [Track] = []
    @Published var privileges: [Int: TrackPrivilege] = [:]
    @Published var isLoading = true
    @Published var isLoadingMore = false
    @Published private(set) var isRefreshing = false
    @Published var errorMessage: String?
    @Published var filter = ""
    private(set) var loadedScope: String?
    private var loadedStorageScope: String?
    private var reducedRecommendationIDs: Set<Int> = []
    private var recommendationReplacements: [Int: Track] = [:]
    private var removedTrackIDs: Set<Int> = []
    private var loadGeneration = 0
    private var editedDescription: String?
    private var editedCoverURL: String?
    private let detailLoader: (Int) async throws -> MusicAPI.PlaylistDetailResponse
    private let tracksLoader: ([Int]) async throws -> MusicAPI.SongDetailResponse
    private let snapshots: PlaylistSnapshotStore?
    private let accountScope: @MainActor () -> String?

    init(playlistID: Int,
         sourcePlatform: MusicPlatform? = nil,
         savedOwnerScope: String? = nil,
         snapshots: PlaylistSnapshotStore? = .shared,
         preparesArtwork: Bool = false,
         accountScope: @escaping @MainActor () -> String? = { AccountStore.shared.offlineScope },
         detailLoader: @escaping (Int) async throws -> MusicAPI.PlaylistDetailResponse = { try await MusicAPI.playlistDetail(id: $0) },
         tracksLoader: @escaping ([Int]) async throws -> MusicAPI.SongDetailResponse = { try await MusicAPI.songDetails(ids: $0) }) {
        self.playlistID = playlistID
        self.sourcePlatform = sourcePlatform
        self.savedOwnerScope = savedOwnerScope
        self.detailLoader = detailLoader
        self.tracksLoader = tracksLoader
        self.snapshots = snapshots
        self.accountScope = accountScope
        if let scope = accountScope() { loadManualOrder(scope: scope) }
        if let scope = accountScope(), let saved = snapshots?.cachedSnapshot(id: playlistID, scope: storageScope(scope)) {
            loadedScope = scope
            loadedStorageScope = storageScope(scope)
            detail = saved.detail
            privileges = saved.privileges
            // iOS shows the header immediately. Rows wait for disk-only warming
            // once the view knows which thumbnail size its layout uses.
            if !preparesArtwork {
                tracks = saved.detail.tracks
                refreshOrderedTracks()
                isLoading = false
            }
        }
    }

    var canDownloadAll: Bool {
        guard let detail, !isLoading, !isLoadingMore, !tracks.isEmpty else { return false }
        return detail.trackIds.count == detail.trackCount && Set(tracks.map(\.id)) == Set(detail.trackIds.map(\.id))
    }

    /// Songs matching `filter`, in the current sort order. `load` keeps
    /// fetching every remaining page after the first, so the search covers
    /// the whole playlist once loading finishes and updates as pages arrive.
    var filteredTracks: [Track] {
        guard let query = TrackSearch.query(filter) else { return orderedTracks }
        return orderedTracks.filter { TrackSearch.matches($0, query: query) }
    }

    func load(allowNetwork: Bool = true, summary: PlaylistSummary? = nil,
              background: Bool = false, artworkSize: Int? = nil, skipSnapshot: Bool = false) async {
        loadGeneration += 1
        let generation = loadGeneration
        editedDescription = nil
        editedCoverURL = nil
        let scope = accountScope()
        let snapshotScope = scope.map(storageScope)
        if loadedScope != scope || loadedStorageScope != snapshotScope {
            detail = nil
            tracks = []
            privileges = [:]
            reducedRecommendationIDs = []
            recommendationReplacements = [:]
            loadedScope = scope
            loadedStorageScope = snapshotScope
            loadManualOrder(scope: scope)
        }
        removedTrackIDs = []
        isLoading = detail == nil || (tracks.isEmpty && detail?.tracks.isEmpty == false)
        isLoadingMore = false
        isRefreshing = detail != nil
        errorMessage = nil
        defer { if generation == loadGeneration { isLoading = false; isLoadingMore = false; isRefreshing = false } }
        // Without an account scope (the profile is still loading, or failed to)
        // there is no snapshot to read or write; the network still answers.
        if !skipSnapshot || !allowNetwork, let scope, let snapshots {
            var saved = snapshots.cachedSnapshot(id: playlistID, scope: storageScope(scope))
            if saved == nil { saved = await snapshots.load(id: playlistID, scope: storageScope(scope)) }
            guard valid(generation, scope: scope) else { return }
            if let saved {
                let saved = applyingRecommendations(to: saved)
                if allowNetwork, let artworkSize {
                    await warmLeadingArtwork(saved.detail.tracks, size: artworkSize)
                    guard valid(generation, scope: scope) else { return }
                }
                if detail != saved.detail { detail = saved.detail }
                if tracks != saved.detail.tracks { tracks = saved.detail.tracks }
                if privileges != saved.privileges { privileges = saved.privileges }
                isLoading = false
                if background, !saved.needsBackgroundRefresh(summary: summary) { return }
            }
        }
        guard valid(generation, scope: scope) else { return }
        isRefreshing = detail != nil
        if detail == nil, let summary { detail = PlaylistDetail(summary: summary) }
        guard allowNetwork else { return }
        var token: UUID?
        if let snapshotScope, let snapshots {
            token = await snapshots.beginRefresh(id: playlistID, scope: snapshotScope, background: background)
            if token == nil { return }
        }
        defer {
            if let snapshots, let snapshotScope, let token {
                Task { await snapshots.finishRefresh(id: playlistID, scope: snapshotScope, token: token) }
            }
        }
        do {
            let response = try await detailLoader(playlistID)
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            var loaded = response.playlist
            // Some responses include songs but omit membership IDs. Preserve
            // that order without treating a partial response as a complete list.
            if loaded.trackIds.isEmpty, !loaded.tracks.isEmpty {
                loaded.trackIds = loaded.tracks.map { TrackIDRef(id: $0.id) }
            }
            loaded = applyingRecommendations(to: .init(detail: loaded, privileges: [:])).detail
            // A truncated membership response cannot remove the tail of a saved list.
            if loaded.trackIds.count < loaded.trackCount, !tracks.isEmpty {
                errorMessage = String(localized: "歌单数据不完整，请重试")
                return
            }
            if !removedTrackIDs.isEmpty {
                loaded.tracks.removeAll { removedTrackIDs.contains($0.id) }
                loaded.trackIds.removeAll { removedTrackIDs.contains($0.id) }
                loaded.trackCount = loaded.trackIds.count
            }
            let known = Dictionary((tracks + loaded.tracks).map { ($0.id, $0) }, uniquingKeysWith: { old, new in new.preservingCover(from: old) })
            loaded.tracks = loaded.trackIds.compactMap { known[$0.id] }
            let loadedTracks = loaded.tracks.filter { !reducedRecommendationIDs.contains($0.id) }
            if let artworkSize {
                await warmLeadingArtwork(loadedTracks, size: artworkSize)
                guard valid(generation, scope: scope) else { return }
            }
            if let editedDescription { loaded.description = editedDescription }
            if let editedCoverURL { loaded.coverImgUrl = editedCoverURL }
            if detail != loaded { detail = loaded }
            if tracks != loadedTracks { tracks = loadedTracks }
            let ids = Set(loaded.trackIds.map(\.id))
            merge(privileges: response.privileges, retaining: ids)
            isLoading = false
            await save(scope: scope, token: token)
            try await loadRemainingTracks(generation: generation, scope: scope, token: token, background: background)
        } catch {
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            errorMessage = error is OfflineAudioError
                ? String(localized: "无法加载歌单，请重试") : error.localizedDescription
        }
    }

    func applyEditedMetadata(name: String? = nil, description: String? = nil, coverURL: String? = nil, scope: String) async {
        guard scope == loadedScope, scope == accountScope(), var detail else { return }
        if let name, !name.isEmpty { detail.name = name }
        if let description { editedDescription = description; detail.description = description }
        if let coverURL { editedCoverURL = coverURL; detail.coverImgUrl = coverURL }
        self.detail = detail
        try? await snapshots?.updateMetadata(id: playlistID, scope: storageScope(scope), description: description, coverURL: coverURL)
    }

    private func warmLeadingArtwork(_ tracks: [Track], size: Int) async {
        let urls = sortOrder.sorted(tracks).prefix(12).compactMap { $0.album.picUrl?.resizedImageURL(size) }
        let missing = urls.filter { ImageCache.shared.cachedImage(for: $0) == nil }
        if !missing.isEmpty { await ImageCache.shared.warmDiskThumbnails(missing) }
    }

    private func loadRemainingTracks(generation: Int, scope: String?, token: UUID?, background: Bool) async throws {
        guard let detail, tracks.count < detail.trackIds.count else { return }
        isLoadingMore = true
        let loadedIDs = Set(tracks.map(\.id))
        let remaining = detail.trackIds.map(\.id).filter { !loadedIDs.contains($0) && !reducedRecommendationIDs.contains($0) }
        for chunk in stride(from: 0, to: remaining.count, by: 500)
            .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            let response = try await tracksLoader(chunk)
            guard await current(generation, scope: scope, token: token, background: background) else { return }
            let known = Dictionary((tracks + response.songs).map { ($0.id, $0) }, uniquingKeysWith: { old, new in new.preservingCover(from: old) })
            let updated = (self.detail?.trackIds ?? []).compactMap { known[$0.id] }
                .filter { !reducedRecommendationIDs.contains($0.id) && !removedTrackIDs.contains($0.id) }
            if tracks != updated { tracks = updated }
            merge(privileges: response.privileges)
            await save(scope: scope, token: token)
        }
    }

    private func valid(_ generation: Int, scope: String?) -> Bool {
        generation == loadGeneration && !Task.isCancelled && scope == accountScope()
            && loadedStorageScope == scope.map(storageScope)
    }

    private func current(_ generation: Int, scope: String?, token: UUID?, background: Bool) async -> Bool {
        guard valid(generation, scope: scope) else { return false }
        // Each visible caller finishes its own list. The newest refresh alone
        // may save the shared snapshot; superseded background work can stop.
        if background, let snapshots, let scope, let token,
           !(await snapshots.isCurrent(id: playlistID, scope: storageScope(scope), token: token)) { return false }
        return valid(generation, scope: scope)
    }

    private func save(scope: String?, token: UUID?) async {
        guard let snapshots, let scope, let token, var detail, scope == accountScope(),
              loadedStorageScope == storageScope(scope), !Task.isCancelled else { return }
        detail.tracks = tracks
        try? await snapshots.save(.init(detail: detail, privileges: privileges), scope: storageScope(scope), token: token)
    }

    private func merge(privileges list: [TrackPrivilege]?, retaining ids: Set<Int>? = nil) {
        // Publish a complete response once. Mutating the @Published dictionary
        // per song notifies every observer and can copy a retained dictionary
        // for each of the 500 entries in a page.
        var merged = ids.map { ids in privileges.filter { ids.contains($0.key) } } ?? privileges
        for privilege in list ?? [] {
            merged[privilege.id] = privilege
        }
        if merged != privileges { privileges = merged }
    }

    private func storageScope(_ scope: String) -> String {
        if let savedOwnerScope { return savedOwnerScope }
        guard let sourcePlatform else { return scope }
        let owner: String
        if sourcePlatform == .netease {
            owner = AccountStore.shared.activePlatform == .netease ? scope :
                (SavedNeteaseSession.shared.homeAccountID.map(String.init) ?? "guest")
        } else {
            owner = ProviderPlatformOverride.homeScope(for: sourcePlatform)
        }
        return "recommend:\(sourcePlatform.rawValue):\(owner)"
    }

    private func manualOrderKey(scope: String) -> String { "playlistOrder.\(storageScope(scope)).\(playlistID)" }

    private func loadManualOrder(scope: String?) {
        manualOrder = scope.flatMap { UserDefaults.standard.array(forKey: manualOrderKey(scope: $0)) as? [Int] } ?? []
        sortOrder = manualOrder.isEmpty ? .addedNewestFirst : .manual
    }

    private func refreshOrderedTracks() {
        guard sortOrder == .manual else {
            orderedTracks = sortOrder.sorted(tracks)
            return
        }
        let rank = Dictionary(manualOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let ranked = tracks.filter { rank[$0.id] != nil }.sorted { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
        var iterator = ranked.makeIterator()
        // New server tracks keep their normal positions; reorder only known tracks.
        orderedTracks = tracks.map { track in rank[track.id] == nil ? track : iterator.next() ?? track }
    }

    func moveTrack(_ id: Int, relativeTo target: Int, after: Bool) {
        guard id != target, !isLoading, !isLoadingMore, let scope = loadedScope, scope == accountScope(),
              let from = orderedTracks.firstIndex(where: { $0.id == id }) else { return }
        var order = orderedTracks.map(\.id)
        order.remove(at: from)
        guard let index = order.firstIndex(of: target) else { return }
        order.insert(id, at: index + (after ? 1 : 0))
        guard order != orderedTracks.map(\.id) else { return }
        manualOrder = order
        UserDefaults.standard.set(order, forKey: manualOrderKey(scope: scope))
        sortOrder = .manual
    }

    func applyAddition(_ additions: [Track]) {
        guard loadedScope == accountScope() else { return }
        var seen = Set(tracks.map(\.id))
        let new = additions.filter { seen.insert($0.id).inserted }
        guard !new.isEmpty else { return }
        removedTrackIDs.subtract(new.map(\.id))
        tracks.insert(contentsOf: new, at: 0)
        detail?.tracks = tracks
        detail?.trackIds.insert(contentsOf: new.map { TrackIDRef(id: $0.id) }, at: 0)
        detail?.trackCount += new.count
    }

    func remove(_ track: Track) async {
        removedTrackIDs.insert(track.id)
        tracks.removeAll { $0.id == track.id }
        detail?.tracks.removeAll { $0.id == track.id }
        detail?.trackIds.removeAll { $0.id == track.id }
        detail?.trackCount = detail?.trackIds.count ?? 0
        privileges[track.id] = nil
        if let scope = loadedScope, scope == accountScope() {
            try? await snapshots?.remove(trackID: track.id, playlistID: playlistID, scope: storageScope(scope))
        }
    }

    private func applyingRecommendations(to snapshot: PlaylistSnapshot) -> PlaylistSnapshot {
        var snapshot = snapshot
        for (id, replacement) in recommendationReplacements {
            snapshot.replaceRecommendation(id, with: replacement)
        }
        return snapshot
    }

    @discardableResult
    func replaceRecommendation(_ rejected: Track, with replacement: Track) -> Task<Void, Never>? {
        guard tracks.replaceRecommendation(rejected, with: replacement) else { return nil }
        // A replacement occupies the same position in membership as in the
        // visible list, so subsequent pages and offline loads preserve it.
        for (id, previous) in recommendationReplacements where previous.id == rejected.id {
            recommendationReplacements[id] = replacement
        }
        recommendationReplacements[rejected.id] = replacement
        reducedRecommendationIDs.insert(rejected.id)
        if var detail {
            detail.tracks = tracks
            let snapshot = applyingRecommendations(to: .init(detail: detail, privileges: privileges))
            self.detail = snapshot.detail
            privileges = snapshot.privileges
        }
        guard let snapshots, let scope = loadedScope, scope == accountScope() else { return nil }
        return Task {
            guard scope == accountScope() else { return }
            try? await snapshots.replaceRecommendation(trackID: rejected.id, with: replacement,
                                                       playlistID: playlistID, scope: storageScope(scope))
        }
    }
}
