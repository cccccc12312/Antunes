import Combine
import Foundation
import Network
#if os(iOS)
import UIKit
#endif

@MainActor
final class DownloadProgress: ObservableObject {
    struct Value { let received: Int64; let expected: Int64 }
    @Published var values: [UUID: Value] = [:]

    func fraction(for job: DownloadJob) -> Double? {
        if [.verifying, .complete].contains(job.status) { return 1 }
        let value = values[job.id]
        let expected = max(value?.expected ?? 0, job.expectedBytes)
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(value?.received ?? job.receivedBytes) / Double(expected)))
    }
}

/// One track's transfer fraction, split off `TrackDownloadState` so the byte
/// counter that ticks four times a second only redraws its own progress ring.
@MainActor
final class TrackProgressState: ObservableObject {
    @Published private(set) var fraction: Double?
    fileprivate func apply(_ value: Double?) { if value != fraction { fraction = value } }
}

/// One track's download state. Rows observe this instead of the whole manager,
/// so another track's progress event cannot re-evaluate every visible row.
@MainActor
final class TrackDownloadState: ObservableObject {
    struct MenuJob: Equatable {
        let id: UUID
        let status: DownloadStatus
    }

    struct Value: Equatable {
        var menuJob: MenuJob? = nil
        var jobID: UUID?
        var status: DownloadStatus?
        var isDownloaded = false
        var isOffline = false
        var needsNetwork = false
        var accountScope: String?
    }
    let trackID: Int
    let progress = TrackProgressState()
    @Published private(set) var value = Value()

    var jobID: UUID? { value.jobID }
    /// The pending job's status, or nil when the track has no unfinished job.
    var status: DownloadStatus? { value.status }
    var isDownloaded: Bool { value.isDownloaded }
    var isOffline: Bool { value.isOffline }
    var needsNetwork: Bool { value.needsNetwork }
    var accountScope: String? { value.accountScope }

    fileprivate init(trackID: Int) { self.trackID = trackID }
    fileprivate func apply(_ new: Value) { if new != value { value = new } }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared: DownloadManager = {
        let root = OfflineStore.shared.directory.appendingPathComponent("downloads", isDirectory: true)
        let manager = DownloadManager(store: .shared, metadata: .shared, persistence: DownloadCatalogStore(directory: root),
                                      transport: BackgroundDownloadTransport(inbox: root.appendingPathComponent("inbox")),
                                      accountScope: AccountStore.shared.offlineScope)
        manager.observeForeground()
        if !KumonePaths.isOfflineUITest { manager.monitorNetwork() }
        Task { await manager.start() }
        return manager
    }()

    typealias Resolver = (Track, String, String) async throws -> OfflineAudioResource
    typealias MetadataFetcher = (Track, String) async -> Void
    @Published private(set) var jobs: [DownloadJob] = []
    @Published private(set) var collections: [DownloadCollection] = []
    /// 每首歌在磁盘上占用的字节数，供「已下载」列表显示大小。
    @Published private(set) var downloadedBytes: [Int: Int64] = [:]

    @Published private(set) var offlineTracks: [OfflineLibraryTrack] = [] {
        didSet { rebuildDownloadIndex() }
    }
    @Published private(set) var isReady = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var network = DownloadNetworkState.unknown
    private(set) var downloadedTracks: [OfflineLibraryTrack] = []
    private(set) var downloadedTrackIDs: Set<Int> = []
    private(set) var offlineTracksByID: [Int: OfflineLibraryTrack] = [:]
    /// Songs the platform's song cache can play without the network. Downloads
    /// know nothing about the cache, but a row offline needs one answer.
    private(set) var cachedTrackIDs: Set<Int> = []
    private(set) var jobsByTrackID: [Int: DownloadJob] = [:]
    private(set) var pendingJobsByTrackID: [Int: DownloadJob] = [:]
    func isDownloaded(trackID: Int) -> Bool { downloadedTrackIDs.contains(trackID) }
    var pendingJobs: [DownloadJob] {
        jobs.filter { !$0.owners.isEmpty && $0.status != .complete && $0.status != .cancelled }
    }

    var storageAssetIDs: Set<String> {
        Set(catalog.jobs.filter { !$0.owners.isEmpty }.flatMap { [$0.assetID, $0.descriptor?.identity.id].compactMap { $0 } })
    }

    func downloadedSongs(in collectionID: String? = nil) -> [Track] {
        guard let collectionID else { return downloadedTracks.map(\.track) }
        guard let collection = collections.first(where: { $0.id == collectionID }) else { return [] }
        let available = Set(downloadedTracks.map(\.id))
        var seen: Set<Int> = []
        return collection.tracks.filter { available.contains($0.id) && seen.insert($0.id).inserted }
    }

    /// Metadata already held by the phone, shared by all playback entry points.
    func localTracks(for context: PlayContext, likedTrackIDs: Set<Int> = []) -> [Track] {
        guard let scope = accountScope else { return [] }
        if let id = context.downloadCollectionID,
           let collection = collections.first(where: { $0.id == id && $0.accountScope == scope }) {
            return collection.tracks
        }
        switch context.kind {
        case .playlist:
            return offlineTracks.map(\.track).filter { likedTrackIDs.contains($0.id) }
        case .album:
            return offlineTracks.map(\.track).filter { $0.album.id == context.id }.sorted { $0.trackNo < $1.trackNo }
        case .artist:
            return offlineTracks.map(\.track).filter { $0.artists.contains { $0.id == context.id } }
        case .cloud:
            return offlineTracks.map(\.track).filter(\.isCloud)
        case .recents:
            return offlineTracks.compactMap { item -> (Track, Date)? in
                guard let played = item.assets.compactMap(\.lastPlayed).max() else { return nil }
                return (item.track, played)
            }.sorted { $0.1 > $1.1 }.map(\.0)
        default:
            return []
        }
    }
    let progress = DownloadProgress()
    private(set) var accountScope: String?
    /// Scope whose guest downloads were already adopted, so the scan runs once
    /// per launch instead of on every scope activation.
    private var adoptedGuestWork: String?
    private let store: OfflineStore
    private let metadata: OfflineMetadataStore
    private let persistence: DownloadCatalogStore
    private let transport: any DownloadTransport
    private let resolver: Resolver?
    private let metadataFetcher: MetadataFetcher
    private let metadataReader: (Int, String) async -> Track?
    private let cachedTracks: () async -> Set<Int>
    private let retrySleep: (Duration) async throws -> Void
    private var catalog = DownloadCatalog()
    private var networkRetries: [UUID: Int] = [:]
    private var networkRetryTasks: [UUID: Task<Void, Never>] = [:]
    private var workers: [UUID: (attempt: UUID, task: Task<Void, Never>)] = [:]
    private var displayWorkers: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var restoration: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var backgroundCompletion: (() -> Void)?
    private var backgroundEventsDelivered = false
    private var libraryScanID = UUID()
    /// Songs merged while the current scan runs; their entries are newer than
    /// the scan's snapshot, so the scan keeps them when it publishes.
    private var libraryMergedTrackIDs: Set<Int> = []
    private var batchOperations = 0
    private var preparationSuspended = false
    private var foregroundObserver: NSObjectProtocol?
    /// Weak so an entry dies with the last row showing it; the view that asked
    /// for it holds the only strong reference.
    private struct WeakTrackState { weak var state: TrackDownloadState? }
    private var trackStates: [Int: WeakTrackState] = [:]

    init(store: OfflineStore, metadata: OfflineMetadataStore, persistence: DownloadCatalogStore,
         transport: any DownloadTransport, accountScope: String?,
         resolver: Resolver? = nil,
         metadataFetcher: MetadataFetcher? = nil,
         metadataReader: ((Int, String) async -> Track?)? = nil,
         cachedTracks: @escaping () async -> Set<Int> = { await DownloadManager.platformCachedTrackIDs() },
         retrySleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.store = store
        self.metadata = metadata
        self.persistence = persistence
        self.transport = transport
        self.accountScope = accountScope
        self.resolver = resolver
        self.metadataFetcher = metadataFetcher ?? { await metadata.fetchDisplayData(track: $0, scope: $1) }
        self.metadataReader = metadataReader ?? { await metadata.track(id: $0, scope: $1) }
        self.cachedTracks = cachedTracks
        self.retrySleep = retrySleep
    }

    func start() async {
        if let restoration { await restoration.value; return }
        guard !isReady else { return }
        let task = Task {
            await self.restore()
            self.restoration = nil
        }
        restoration = task
        if eventTask == nil {
            let events = transport.events
            eventTask = Task { [weak self] in
                for await event in events {
                    guard let self, !Task.isCancelled else { return }
                    await self.restoration?.value
                    if self.isReady { await self.handle(event) }
                    else if case .backgroundEventsFinished = event {
                        self.backgroundEventsDelivered = true
                        self.finishBackgroundEventsIfPossible()
                    }
                    // Completed receipts remain on disk until restoration can
                    // read the catalog. Drain transient progress in the meantime.
                }
            }
        }
        await task.value
    }

    private func restore() async {
        do {
            catalog = try await persistence.load()
            let discarded = catalog.jobs.filter { $0.owners.isEmpty && $0.status == .cancelled }
            catalog.jobs.removeAll { $0.owners.isEmpty && $0.status == .cancelled }
            for job in discarded { try? await persistence.saveResumeData(nil, jobID: job.id) }
            let received = await transport.restoreTasks()
            let existing = Set(received.keys)
            let receipts = try transport.completedDownloads()
            let receiptTokens = Set(receipts.map(\.token))
            let validTokens = Set(catalog.jobs.filter { $0.accountScope == accountScope && !$0.owners.isEmpty }.compactMap(\.token))
            for token in existing.subtracting(validTokens) { transport.cancel(token: token) }
            for i in catalog.jobs.indices {
                guard !catalog.jobs[i].owners.isEmpty, catalog.jobs[i].status != .complete else { continue }
                let job = catalog.jobs[i]
                if job.accountScope != accountScope {
                    if job.status != .paused { catalog.jobs[i].status = .waitingAccount }
                    catalog.jobs[i].attempt = nil
                } else if ![.paused, .cancelled, .failed, .unavailable].contains(job.status),
                          !existing.contains(job.token ?? ""), !receiptTokens.contains(job.token ?? "") {
                    catalog.jobs[i].status = .queued
                    catalog.jobs[i].attempt = nil
                }
            }
            // Existing completed files recover a crash between importing audio
            // and saving a complete job. No second download is necessary.
            await reconcileCompletedAssets()
            try? await store.removeUnretained(keeping: storageAssetIDs)
            for job in catalog.jobs {
                guard let token = job.token, let receivedBytes = received[token],
                      !receiptTokens.contains(token) else { continue }
                guard current(job), [.resolving, .downloading, .waitingNetwork, .verifying].contains(job.status),
                      let descriptor = job.descriptor else {
                    transport.cancel(token: token)
                    continue
                }
                do {
                    try await store.reserveDownload(token: token, bytes: max(0, descriptor.byteCount - receivedBytes))
                    guard current(job), let i = index(job.id) else {
                        transport.cancel(token: token)
                        await store.releaseDownloadReservation(token: token)
                        continue
                    }
                    catalog.jobs[i].receivedBytes = receivedBytes
                    catalog.jobs[i].expectedBytes = descriptor.byteCount
                } catch {
                    transport.cancel(token: token)
                    await fail(job: job, error: error)
                }
            }
            for receipt in receipts { await handle(.finished(receipt)) }
            try await persist()
            isReady = true
            errorMessage = nil
            publish()
            await refreshLibrary()
            setNetwork(network)
        } catch {
            errorMessage = String(localized: "无法读取下载记录，请重试")
        }
    }

    func activate(accountScope scope: String?) {
        guard accountScope != scope else { return }
        libraryScanID = UUID()
        libraryMergedTrackIDs = []
        accountScope = scope
        offlineTracks = []
        for job in catalog.jobs where job.accountScope != scope {
            displayWorkers.removeValue(forKey: job.id)?.task.cancel()
        }
        for i in catalog.jobs.indices where catalog.jobs[i].accountScope != scope && catalog.jobs[i].status != .complete {
            let job = catalog.jobs[i]
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            if let token = job.token {
                transport.cancel(token: token)
                Task { await store.releaseDownloadReservation(token: token) }
            }
            catalog.jobs[i].attempt = nil
            if ![.paused, .cancelled, .unavailable, .failed].contains(job.status) { catalog.jobs[i].status = .waitingAccount }
        }
        for i in catalog.jobs.indices where catalog.jobs[i].accountScope == scope && catalog.jobs[i].status == .waitingAccount {
            catalog.jobs[i].status = .queued
        }
        publish()
        guard isReady else { return }
        batchOperations += 1
        Task {
            defer { batchOperations -= 1; schedule() }
            guard accountScope == scope else { return }
            // Audio downloaded before anyone signed in belongs to whoever just
            // did; move it into this account instead of leaving it orphaned.
            if let scope, scope != AccountStore.guestScope, adoptedGuestWork != scope {
                do {
                    let guest = AccountStore.guestScope
                    let records = try await store.availableRecords(accountScope: guest)
                    for trackID in Set(records.map { $0.descriptor.identity.trackID }) {
                        guard accountScope == scope else { return }
                        if let track = await metadata.track(id: trackID, scope: guest),
                           await metadata.track(id: trackID, scope: scope) == nil {
                            try await metadata.save(track: track, scope: scope)
                        }
                    }
                    guard accountScope == scope else { return }
                    _ = try await store.adopt(recordsFrom: guest, into: scope)
                    adoptedGuestWork = scope
                } catch {
                    // Keep the original records and retry on a later activation.
                }
            }
            await reconcileCompletedAssets()
            guard accountScope == scope else { return }
            publish()
            try? await persist()
            guard accountScope == scope else { return }
            await refreshLibrary()
        }
    }

    func enqueue(track: Track, quality: String, allowsMetered: Bool) async {
        await enqueue(tracks: [track], owner: "single:\(track.id)", name: nil, quality: quality, allowsMetered: allowsMetered)
    }

    @discardableResult
    func enqueue(tracks: [Track], owner: String, name: String?, quality: String, allowsMetered: Bool) async -> Bool {
        let requestedScope = accountScope
        let sourceMode = PlaybackSources.shared.mode.rawValue
        await start()
        guard isReady else { return false }
        guard let scope = accountScope, scope == requestedScope,
              scope != AccountStore.guestScope else {
            if accountScope == requestedScope { errorMessage = String(localized: "登录后即可下载歌曲") }
            return false
        }
        guard !tracks.isEmpty else { return false }
        if let name {
            catalog.collections.removeAll { $0.id == owner && $0.accountScope == scope }
            catalog.collections.append(.init(id: owner, accountScope: scope, name: name, tracks: tracks,
                                             savedAt: Date()))
        }
        var seen: Set<Int> = []
        var resumableIDs: Set<UUID> = []
        for track in tracks where seen.insert(track.id).inserted {
            if let i = catalog.jobs.firstIndex(where: { $0.accountScope == scope && $0.track.id == track.id && $0.quality == quality && $0.sourceMode == sourceMode }) {
                catalog.jobs[i].owners.insert(owner)
                let job = catalog.jobs[i]
                // A new explicit request resumes a paused/waiting shared job.
                // Active requests can gain approval from another owner without
                // revoking the networks their existing owner already allowed.
                // A live transfer keeps its bytes: its request is only rebuilt
                // once the path turns metered (see setNetwork).
                if job.status.canResume {
                    resumableIDs.insert(job.id)
                } else if allowsMetered && !job.allowsMetered {
                    if job.status == .downloading { catalog.jobs[i].allowsMetered = true }
                    else { resumableIDs.insert(job.id) }
                }
            } else {
                var job = DownloadJob(scope: scope, track: track, quality: quality, owner: owner, allowsMetered: allowsMetered)
                job.sourceMode = sourceMode
                catalog.jobs.append(job)
            }
        }
        if name != nil {
            let obsolete = catalog.jobs.filter { $0.accountScope == scope && $0.owners.contains(owner) && !seen.contains($0.track.id) }.map(\.id)
            for id in obsolete {
                guard let i = index(id) else { continue }
                catalog.jobs[i].owners.remove(owner)
                if catalog.jobs[i].owners.isEmpty { await cancel(id) }
            }
        }
        // Attach every owner before restarting shared jobs, so the scheduler
        // always sees the complete collection request.
        publish()
        await resumeJobs(resumableIDs, allowsMetered: allowsMetered, restartingActive: true)
        publish()
        do { try await persist(); errorMessage = nil; schedule(); return true }
        catch { errorMessage = String(localized: "无法保存下载任务"); return false }
    }

    func pause(_ id: UUID) async {
        await pauseJobs([id])
    }

    func pauseAll() async { await pauseJobs(Set(pendingJobs.map(\.id))) }

    func pauseCollection(_ owner: String) async {
        await pauseJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)))
    }

    private func pauseJobs(_ ids: Set<UUID>) async {
        var paused: [(job: DownloadJob, stamp: UUID)] = []
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) && catalog.jobs[i].accountScope == accountScope {
            let job = catalog.jobs[i]
            guard [.queued, .resolving, .downloading, .waitingNetwork].contains(job.status) else { continue }
            let stamp = UUID()
            paused.append((job, stamp))
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            catalog.jobs[i].status = .paused
            catalog.jobs[i].attempt = stamp
        }
        guard !paused.isEmpty else { return }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        publish()
        try? await persist()
        for (job, stamp) in paused {
            guard let token = job.token else { continue }
            let data = await transport.pause(token: token)
            await store.releaseDownloadReservation(token: token)
            if let i = index(job.id), catalog.jobs[i].attempt == stamp, catalog.jobs[i].status == .paused {
                if let data { try? await persistence.saveResumeData(data, jobID: job.id) }
            }
        }
    }

    func resume(_ id: UUID, allowsMetered: Bool? = nil) async {
        await resumeJobs([id], allowsMetered: allowsMetered)
    }

    func resumeAll(failedOnly: Bool = false, allowsMetered: Bool? = nil) async {
        let jobs = pendingJobs.filter { !failedOnly || [.failed, .unavailable].contains($0.status) }
        await resumeJobs(Set(jobs.map(\.id)), allowsMetered: allowsMetered)
    }

    func resumeCollection(_ owner: String, allowsMetered: Bool? = nil) async {
        await resumeJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)), allowsMetered: allowsMetered)
    }

    private func resumeJobs(_ ids: Set<UUID>, allowsMetered: Bool? = nil, restartingActive: Bool = false) async {
        var resumed: [DownloadJob] = []
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) && catalog.jobs[i].accountScope == accountScope {
            let job = catalog.jobs[i]
            guard job.status.canResume || (restartingActive && [.queued, .resolving, .downloading].contains(job.status)) else { continue }
            // A job waiting for the network keeps its session task and its bytes;
            // changing its network policy in either direction must rebuild the
            // task, because the request and resume data carry the old limits.
            let policy = allowsMetered ?? job.allowsMetered
            if job.status == .waitingNetwork, job.attempt != nil, policy == job.liveTransferAllowsMetered {
                continue
            }
            resumed.append(job)
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            if job.status == .cancelled { catalog.jobs[i].resetTransferState() }
            catalog.jobs[i].attempt = nil
            catalog.jobs[i].status = .queued
            catalog.jobs[i].errorMessage = nil
            catalog.jobs[i].retries = 0
            if let allowsMetered { catalog.jobs[i].allowsMetered = allowsMetered }
            if catalog.jobs[i].owners.isEmpty { catalog.jobs[i].owners.insert("single:\(job.track.id)") }
            if let token = job.token { transport.cancel(token: token) }
        }
        guard !resumed.isEmpty else { return }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        publish()
        try? await persist()
        for job in resumed {
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            // Resume blobs contain the previous request's network restrictions.
            if (allowsMetered ?? job.allowsMetered) != job.liveTransferAllowsMetered {
                try? await persistence.saveResumeData(nil, jobID: job.id)
            }
        }
    }

    func cancel(_ id: UUID) async {
        await cancelJobs([id])
    }

    func cancelAll() async {
        await cancelJobs(Set(pendingJobs.map(\.id)))
    }

    func cancelCollection(_ owner: String) async {
        await cancelJobs(Set(pendingJobs.filter { $0.owners.contains(owner) }.map(\.id)), owner: owner)
    }

    @discardableResult
    private func cancelJobs(_ ids: Set<UUID>, owner: String? = nil, deletingTracks: Set<Int> = []) async -> Bool {
        guard let scope = accountScope else { return false }
        var cancelled: [DownloadJob] = []
        var changed = false
        // Invalidate every selected attempt before yielding so completion and
        // retry callbacks cannot advance the queue while it is being cancelled.
        for i in catalog.jobs.indices where ids.contains(catalog.jobs[i].id) && catalog.jobs[i].accountScope == accountScope {
            let job = catalog.jobs[i]
            if let owner {
                guard catalog.jobs[i].owners.remove(owner) != nil else { continue }
                changed = true
                if !catalog.jobs[i].owners.isEmpty { continue }
            }
            changed = true
            cancelled.append(job)
            cancelNetworkRetry(job.id)
            workers.removeValue(forKey: job.id)?.task.cancel()
            displayWorkers.removeValue(forKey: job.id)?.task.cancel()
            catalog.jobs[i].resetTransferState()
            catalog.jobs[i].status = .cancelled
            catalog.jobs[i].owners = []
            if let token = job.token { transport.cancel(token: token) }
        }
        guard changed || !deletingTracks.isEmpty else { return true }
        batchOperations += 1
        defer { batchOperations -= 1; schedule() }
        let cancelledIDs = Set(cancelled.map(\.id))
        catalog.jobs.removeAll { cancelledIDs.contains($0.id) }
        progress.values = progress.values.filter { !cancelledIDs.contains($0.key) }
        if !deletingTracks.isEmpty { offlineTracks.removeAll { deletingTracks.contains($0.id) } }
        publish()
        try? await persist()
        for job in cancelled {
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            if deletingTracks.isEmpty {
                if let assetID = job.assetID { try? await store.removeRetention(id: assetID, owner: job.retentionOwner) }
                if job.status != .complete, let descriptor = job.descriptor { try? await store.remove(id: descriptor.identity.id) }
            }
            try? await persistence.saveResumeData(nil, jobID: job.id)
        }
        var succeeded = true
        if !deletingTracks.isEmpty {
            do { try await store.removeDownloads(trackIDs: deletingTracks, accountScope: scope) }
            catch { succeeded = false }
        }
        if !cancelled.isEmpty || !deletingTracks.isEmpty { await refreshLibrary() }
        await pruneCollections()
        return succeeded
    }

    /// A saved collection must not outlive its content: once none of its songs
    /// has a job of its own or audio on disk, its page would only ever be empty.
    private func pruneCollections() async {
        guard let scope = accountScope else { return }
        let owners = Set(catalog.jobs.filter { $0.accountScope == scope }.flatMap(\.owners))
        let stale = Set(catalog.collections.filter {
            $0.accountScope == scope && !owners.contains($0.id)
                && !$0.tracks.contains { downloadedTrackIDs.contains($0.id) }
        }.map(\.id))
        guard !stale.isEmpty else { return }
        catalog.collections.removeAll { $0.accountScope == scope && stale.contains($0.id) }
        publish()
        try? await persist()
    }

    func removeDownloads(trackID: Int) async {
        await cancelJobs(Set(jobs.filter { $0.track.id == trackID && !$0.owners.isEmpty }.map(\.id)))
    }

    func deleteLocalAudio(trackID: Int) async {
        await deleteLocalAudio(trackIDs: [trackID])
    }

    @discardableResult
    func deleteLocalAudio(trackIDs: Set<Int>) async -> Bool {
        guard !trackIDs.isEmpty else { return true }
        guard let scope = accountScope else { return false }
        let ids = Set(jobs.filter { trackIDs.contains($0.track.id) && !$0.owners.isEmpty }.map(\.id))
        guard await cancelJobs(ids, deletingTracks: trackIDs) else { return false }
        await metadata.removeLyrics(trackIDs: trackIDs, scope: scope)
        return true
    }

    func setNetwork(_ value: DownloadNetworkState) {
        network = value
        let metered = value.connected && (value.expensive || value.constrained)
        // Transfers approved for cellular after their Wi-Fi-only request started
        // would stall here; rebuild them with the approved policy.
        let widened = Set(catalog.jobs.filter {
            metered && $0.accountScope == accountScope && !$0.owners.isEmpty && $0.attempt != nil
                && [.downloading, .waitingNetwork].contains($0.status) && $0.allowsMetered && !$0.liveTransferAllowsMetered
        }.map(\.id))
        if !widened.isEmpty { Task { await resumeJobs(widened, restartingActive: true) } }
        for i in catalog.jobs.indices where catalog.jobs[i].accountScope == accountScope && !catalog.jobs[i].owners.isEmpty {
            if !value.permits(catalog.jobs[i]) { cancelNetworkRetry(catalog.jobs[i].id) }
            if !value.permits(catalog.jobs[i]), catalog.jobs[i].status == .resolving {
                workers.removeValue(forKey: catalog.jobs[i].id)?.task.cancel()
                catalog.jobs[i].attempt = nil
                catalog.jobs[i].status = .waitingNetwork
            }
            if !value.permits(catalog.jobs[i]), [.queued, .downloading].contains(catalog.jobs[i].status) {
                catalog.jobs[i].status = .waitingNetwork
            } else if value.permits(catalog.jobs[i]), catalog.jobs[i].status == .waitingNetwork,
                      networkRetryTasks[catalog.jobs[i].id] == nil {
                catalog.jobs[i].status = catalog.jobs[i].attempt == nil ? .queued : .downloading
            }
        }
        publish()
        if value.isKnown, !value.connected { Task { await refreshCachedTracks() } }
        if isReady { Task { try? await persist() } }
        if isReady {
            for job in catalog.jobs where job.status == .complete && job.metadataPending { fetchMetadata(job) }
        }
        schedule()
    }

    func shutdown() {
        isReady = false
        networkRetryTasks.values.forEach { $0.cancel() }
        networkRetryTasks.removeAll()
        eventTask?.cancel()
        workers.values.forEach { $0.task.cancel() }
        displayWorkers.values.forEach { $0.task.cancel() }
        monitor?.cancel()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    func preparationExpired(jobID: UUID, attempt: UUID) {
        guard let i = index(jobID), catalog.jobs[i].accountScope == accountScope,
              [.resolving, .downloading].contains(catalog.jobs[i].status),
              catalog.jobs[i].attempt == attempt, workers[jobID]?.attempt == attempt else { return }
        preparationSuspended = true
        let token = catalog.jobs[i].token
        workers.removeValue(forKey: jobID)?.task.cancel()
        catalog.jobs[i].attempt = nil
        catalog.jobs[i].status = network.permits(catalog.jobs[i]) ? .queued : .waitingNetwork
        publish()
        Task {
            if let token { await store.releaseDownloadReservation(token: token) }
            try? await persist()
        }
    }

    func resumeAfterForeground() {
        preparationSuspended = false
        if !isReady { Task { await start() }; return }
        setNetwork(network)
    }

    private func schedule() {
        guard isReady, batchOperations == 0, !preparationSuspended else { return }
        var running = catalog.jobs.filter { $0.accountScope == accountScope && ($0.status.isWorking || ($0.status == .waitingNetwork && $0.attempt != nil && network.permits($0))) }.count
        let limit = network.expensive ? 1 : 2
        var changed = false
        for i in catalog.jobs.indices where running < limit {
            let job = catalog.jobs[i]
            guard job.accountScope == accountScope, !job.owners.isEmpty,
                  job.status == .queued else { continue }
            // Cached audio can be promoted even without a connection.
            catalog.jobs[i].status = .resolving
            let attempt = UUID()
            catalog.jobs[i].attempt = attempt
            let scheduled = catalog.jobs[i]
            running += 1
            changed = true
            workers[job.id] = (attempt, Task { await self.prepare(scheduled) })
        }
        if changed { publish() }
    }

    private func prepare(_ job: DownloadJob) async {
        defer {
            if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil; schedule() }
        }
        guard let token = job.token else { return }
        #if os(iOS)
        let activity = DownloadPreparationActivity { [weak self] in
            if let attempt = job.attempt { self?.preparationExpired(jobID: job.id, attempt: attempt) }
        }
        defer { activity.end() }
        #endif
        guard current(job) else { return }
        do {
            try await persist()
            try await metadata.save(track: job.track, scope: job.accountScope)
            guard current(job), let i = index(job.id) else { return }
            guard network.permits(catalog.jobs[i]) else {
                catalog.jobs[i].status = .waitingNetwork
                catalog.jobs[i].attempt = nil
                publish()
                try await persist()
                return
            }
            let level = job.fallbackQuality ?? job.quality
            let resource: OfflineAudioResource
            if let resolver {
                resource = try await resolver(job.track, level, job.accountScope)
            } else {
                // 旧任务里存的 "automatic" 也走统一解析入口（迁移到路径优先）。
                let mode = job.sourceMode.map(PlaybackSources.Mode.init(stored:))
                resource = try await MusicAPI.songDownloadResource(track: job.track, level: level, accountScope: job.accountScope,
                                                                    mode: mode, allowsMetered: job.liveTransferAllowsMetered)
            }
            guard current(job), let i = index(job.id) else { return }
            guard network.permits(catalog.jobs[i]) else {
                catalog.jobs[i].status = .waitingNetwork
                catalog.jobs[i].attempt = nil
                publish()
                try await persist()
                return
            }
            // 汽水这类平台解析出来的直链本身就是「已在本地解密的音轨」（file://），
            // 后台下载会话不接受 file URL（NSURLErrorUnsupportedURL -1002），直接迁入离线库。
            if resource.url.isFileURL {
                if needsFreshSQ(job, resource.descriptor, file: resource.url) {
                    await retryAtLowerTier(job: job, resource: resource.descriptor, error: OfflineAudioError.invalidAudio)
                    return
                }
                if await importLocalResource(resource, job: job) { return }
                await retryAtLowerTier(job: job, resource: resource.descriptor, error: OfflineAudioError.incomplete)
                return
            }
            guard current(job) else { return }
            var resumeData = await persistence.resumeData(jobID: job.id)
            guard current(job), let i = index(job.id) else { return }
            let received = catalog.jobs[i].receivedBytes
            // Resume data embeds the old URL. A CDN switch starts over, so
            // discard it before reserving disk space for the full transfer.
            if resumeData != nil, catalog.jobs[i].descriptor != resource.descriptor
                || received < 0 || received > resource.descriptor.byteCount
                || CDNHost.preferred(for: resource.url) != resource.url {
                resumeData = nil
                try await persistence.saveResumeData(nil, jobID: job.id)
            }
            guard current(job), let i = index(job.id) else { return }
            if resumeData == nil {
                catalog.jobs[i].receivedBytes = 0
                progress.values[job.id] = nil
            }
            // Valid resume bytes already occupy disk space; reserve only what
            // is still missing, alongside the other active transfers.
            let remainingBytes = resource.descriptor.byteCount - catalog.jobs[i].receivedBytes
            try await store.reserveDownload(token: token, bytes: remainingBytes)
            guard current(job), let i = index(job.id) else { await store.releaseDownloadReservation(token: token); return }
            catalog.jobs[i].descriptor = resource.descriptor
            catalog.jobs[i].expectedBytes = resource.descriptor.byteCount
            catalog.jobs[i].status = .downloading
            catalog.jobs[i].transferAllowsMetered = catalog.jobs[i].allowsMetered
            publish()
            try await persist()
            guard current(job), let i = index(job.id) else { await store.releaseDownloadReservation(token: token); return }
            transport.start(resource: resource, token: token, allowsMetered: catalog.jobs[i].liveTransferAllowsMetered, resumeData: resumeData)
            fetchMetadata(job)
        } catch {
            await fail(job: job, error: error)
        }
    }

    private func handle(_ event: DownloadTransportEvent) async {
        switch event {
        case let .progress(token, received, expected):
            guard let i = index(token: token), catalog.jobs[i].accountScope == accountScope else { return }
            progress.values[catalog.jobs[i].id] = .init(received: received, expected: expected)
            catalog.jobs[i].receivedBytes = received
            if catalog.jobs[i].status == .waitingNetwork, network.permits(catalog.jobs[i]) {
                catalog.jobs[i].status = .downloading; publish()
            }
            // Only this track's ring, so a transfer cannot redraw the whole list.
            trackStates[catalog.jobs[i].track.id]?.state?.progress.apply(progress.fraction(for: catalog.jobs[i]))
            let total = max(expected, catalog.jobs[i].descriptor?.byteCount ?? catalog.jobs[i].expectedBytes)
            await store.updateDownloadReservation(token: token, remainingBytes: max(0, total - received))
        case let .waiting(token):
            guard let i = index(token: token), [.downloading, .waitingNetwork].contains(catalog.jobs[i].status) else { return }
            catalog.jobs[i].status = .waitingNetwork
            publish()
            try? await persist()
        case let .finished(receipt):
            guard let i = index(token: receipt.token), catalog.jobs[i].accountScope == accountScope,
                  !catalog.jobs[i].owners.isEmpty, let descriptor = catalog.jobs[i].descriptor else {
                transport.acknowledge(receipt)
                return
            }
            let job = catalog.jobs[i]
            if job.status == .complete { transport.acknowledge(receipt); return }
            guard [200, 206].contains(receipt.statusCode), descriptor.identity.format.accepts(mimeType: receipt.mimeType) else {
                transport.acknowledge(receipt)
                if [401, 403, 404, 416].contains(receipt.statusCode), job.retries < 1 {
                    // 复用播放直链时，签名过期就会 4xx：丢掉快照，重试回到平台下载接口。
                    if descriptor.identity.source == MusicAPI.playbackSourceTag {
                        PlayerService.shared.forgetPlaybackStream(trackID: descriptor.identity.trackID)
                    }
                    try? await persistence.saveResumeData(nil, jobID: job.id)
                    guard current(job), let i = index(job.id) else { return }
                    catalog.jobs[i].retries += 1
                    catalog.jobs[i].attempt = nil
                    catalog.jobs[i].status = .queued
                    await store.releaseDownloadReservation(token: receipt.token)
                    publish(); try? await persist(); schedule()
                } else { await retryAtLowerTier(job: job, resource: descriptor, error: OfflineAudioError.invalidResponse) }
                return
            }
            catalog.jobs[i].status = .verifying
            catalog.jobs[i].receivedBytes = descriptor.byteCount
            catalog.jobs[i].expectedBytes = descriptor.byteCount
            progress.values[job.id] = .init(received: descriptor.byteCount, expected: descriptor.byteCount)
            publish()
            try? await persist()
            guard current(job) else { transport.acknowledge(receipt); return }
            do {
                let file = transport.inbox.appendingPathComponent(receipt.fileName)
                if needsFreshSQ(job, descriptor, file: file) { throw OfflineAudioError.invalidAudio }
                try await store.importDownload(at: file, descriptor: descriptor)
                if current(job) { await complete(job: job, descriptor: descriptor) }
                else { try? await store.remove(id: descriptor.identity.id) }
            } catch {
                transport.acknowledge(receipt)
                await retryAtLowerTier(job: job, resource: descriptor, error: error)
                return
            }
            transport.acknowledge(receipt)
            await store.releaseDownloadReservation(token: receipt.token)
        case let .failed(token, domain, code, resumeData):
            guard let i = index(token: token), ![.complete, .paused, .cancelled].contains(catalog.jobs[i].status) else { return }
            let job = catalog.jobs[i]
            transport.cancel(token: token)
            await store.releaseDownloadReservation(token: token)
            guard current(job) else { return }
            if let resumeData { try? await persistence.saveResumeData(resumeData, jobID: job.id) }
            guard current(job) else { return }
            if ConnectivityFailure.matches(NSError(domain: domain, code: code)) {
                await fail(job: job, error: NSError(domain: domain, code: code))
            } else {
                let hadResumeData = await persistence.resumeData(jobID: job.id) != nil
                guard current(job) else { return }
                if let source = job.descriptor?.identity.source, source == MusicAPI.playbackSourceTag {
                    PlayerService.shared.forgetPlaybackStream(trackID: job.track.id)
                }
                if hadResumeData, job.retries < 1 {
                    try? await persistence.saveResumeData(nil, jobID: job.id)
                    guard current(job), let i = index(job.id) else { return }
                    catalog.jobs[i].retries += 1
                    catalog.jobs[i].attempt = nil
                    catalog.jobs[i].status = .queued
                    publish(); try? await persist(); schedule()
                } else { await fail(job: job, error: NSError(domain: domain, code: code)) }
            }
        case .backgroundEventsFinished:
            // Register the next small batch with the system before handing
            // execution back to iOS; metadata work does not delay this handoff.
            let preparing = Array(workers.values)
            for worker in preparing { await worker.task.value }
            try? await persist()
            backgroundEventsDelivered = true
            finishBackgroundEventsIfPossible()
        }
    }

    private func canRefreshSQ(_ job: DownloadJob, _ resource: OfflineAudioDescriptor) -> Bool {
        resource.identity.source == MusicAPI.playbackSourceTag &&
            resource.identity.quality == "lossless" && job.retries == 0 &&
            job.sourceMode != PlaybackSources.Mode.custom.rawValue &&
            job.sourceMode != PlaybackSources.Mode.accounts.rawValue &&
            resource.preservesDeclaredQuality != true &&
            QQMusicAuth.shared.trackMeta(for: job.track.id) != nil
    }

    private func needsFreshSQ(_ job: DownloadJob, _ descriptor: OfflineAudioDescriptor, file: URL) -> Bool {
        guard canRefreshSQ(job, descriptor),
              let raw = OfflineAudioValidator.measuredQuality(url: file, bytes: descriptor.byteCount),
              let measured = AudioQuality(rawValue: raw) else { return false }
        return measured.qualityRank < AudioQuality.lossless.qualityRank
    }

    private func retryAtLowerTier(job: DownloadJob, resource: OfflineAudioDescriptor, error: Error) async {
        guard current(job), let offline = error as? OfflineAudioError,
              [.incomplete, .invalidAudio, .invalidResponse, .checksumMismatch].contains(offline) else {
            await fail(job: job, error: error)
            return
        }
        // A rejected playback snapshot must not skip the official SQ download.
        if canRefreshSQ(job, resource) {
            PlayerService.shared.forgetPlaybackStream(trackID: job.track.id)
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            try? await persistence.saveResumeData(nil, jobID: job.id)
            guard current(job), let i = index(job.id) else { return }
            catalog.jobs[i].retries += 1
            catalog.jobs[i].attempt = nil
            catalog.jobs[i].descriptor = nil
            catalog.jobs[i].receivedBytes = 0
            catalog.jobs[i].expectedBytes = 0
            catalog.jobs[i].status = .queued
            progress.values[job.id] = nil
            publish()
            try? await persist()
            schedule()
            return
        }
        let wanted = MusicAPI.downloadFallbackLevels(from: job.fallbackQuality ?? job.quality)
        // A custom rendition can be labelled by its measured codec, not the token
        // that was tried. On transfer failure don't skip the remaining source tiers.
        let used = job.sourceMode == PlaybackSources.Mode.custom.rawValue ? 0 : (wanted.firstIndex(of: resource.identity.quality) ?? 0)
        guard let next = wanted.dropFirst(used + 1).first else { await fail(job: job, error: error); return }
        if let token = job.token { await store.releaseDownloadReservation(token: token) }
        try? await persistence.saveResumeData(nil, jobID: job.id)
        guard current(job), let i = index(job.id) else { return }
        catalog.jobs[i].fallbackQuality = next
        catalog.jobs[i].receivedBytes = 0
        catalog.jobs[i].expectedBytes = 0
        catalog.jobs[i].descriptor = nil
        catalog.jobs[i].retries = 0
        catalog.jobs[i].attempt = nil
        catalog.jobs[i].status = .queued
        if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil }
        progress.values[job.id] = nil
        publish()
        try? await persist()
        schedule()
    }

    /// 下载完成后在「文件」App 里放一份镜像：Antunes/<平台>-<用户名>/<歌手 - 歌名>.<ext>。
    /// 只影响可见性，失败也不影响离线播放，所以整段吞掉错误。
    private func mirrorToDocuments(job: DownloadJob, recordID: String, format: String) async {
        guard let source = try? await store.fileURL(forID: recordID) else { return }
        let scope = job.accountScope
        let label = await MainActor.run { Self.mirrorFolder(scope: scope) }
        OfflineMirror.expose(source, recordID: recordID, platform: label.0, user: label.1,
                             title: job.track.name, artist: job.track.artistNames,
                             ext: format)
    }

    /// scope（`netease:123` / `qq:456` / `extra:...`）→（平台名, 用户名）。
    @MainActor
    private static func mirrorFolder(scope: String) -> (String, String) {
        if scope.hasPrefix("qq:") {
            return ("QQ音乐", QQMusicAuth.shared.nickname)
        }
        if scope.hasPrefix("netease:") {
            return ("网易云", AccountStore.shared.profile?.nickname ?? "")
        }
        let platform = ExtraPlatformAuthStore.shared.activePlatform?.displayName ?? "自定义音源"
        return (platform, ExtraPlatformAuthStore.shared.nickname)
    }

    private func complete(job: DownloadJob, descriptor: OfflineAudioDescriptor) async {
        guard current(job) else { return }
        do {
            try await store.retain(id: descriptor.identity.id, owner: job.retentionOwner)
            guard current(job) else {
                try? await store.removeRetention(id: descriptor.identity.id, owner: job.retentionOwner)
                return
            }
            let saved = try await store.availableRecords(accountScope: job.accountScope, trackID: job.track.id)
                .first { $0.id == descriptor.identity.id }?.descriptor ?? descriptor
            guard current(job), let i = index(job.id) else {
                try? await store.removeRetention(id: descriptor.identity.id, owner: job.retentionOwner)
                return
            }
            catalog.jobs[i].assetID = saved.identity.id
            catalog.jobs[i].descriptor = saved
            catalog.jobs[i].receivedBytes = saved.byteCount
            catalog.jobs[i].expectedBytes = saved.byteCount
            catalog.jobs[i].status = .complete
            await mirrorToDocuments(job: job, recordID: saved.identity.id, format: saved.identity.format.rawValue)
            cancelNetworkRetry(job.id)
            catalog.jobs[i].errorMessage = nil
            await mergeLibraryEntry(trackID: job.track.id, scope: job.accountScope, fallbackTrack: job.track)
            publish()
            try await persist()
            guard current(job), let i = index(job.id) else { return }
            // Move only the overlapping collection/single-song intentions to
            // the new version after it is complete. Other collections keep
            // their existing download, and failed upgrades leave it intact.
            let oldIDs = catalog.jobs.filter {
                $0.id != job.id && $0.accountScope == job.accountScope && $0.track.id == job.track.id
                    && !$0.owners.isDisjoint(with: catalog.jobs[i].owners)
            }.map(\.id)
            for oldID in oldIDs {
                guard current(job), let oldIndex = index(oldID), let newIndex = index(job.id) else { break }
                catalog.jobs[oldIndex].owners.subtract(catalog.jobs[newIndex].owners)
                if catalog.jobs[oldIndex].owners.isEmpty { await cancel(oldID) }
            }
            guard current(job) else { return }
            try await persist()
            try? await persistence.saveResumeData(nil, jobID: job.id)
            if let token = job.token { await store.releaseDownloadReservation(token: token) }
            FLACFileStore.removeCachedCopies(forTrackID: job.track.id)
            #if os(iOS)
            try? await AudioCache.shared.remove(trackID: job.track.id)
            await CustomSourceAudioFiles.shared.evict(trackID: job.track.id)
            #endif
            guard current(job), let i = index(job.id) else { return }
            fetchMetadata(catalog.jobs[i])
            if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil }
            schedule()
        } catch { await fail(job: job, error: error) }
    }

    private func fail(job: DownloadJob, error: Error) async {
        guard current(job) else { return }
        if let token = job.token { await store.releaseDownloadReservation(token: token) }
        guard current(job), let i = index(job.id) else { return }
        let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]
        let retries = networkRetries[job.id, default: 0]
        let waitsForNetwork = ConnectivityFailure.matches(error)
            && (!network.permits(catalog.jobs[i]) || retries < delays.count)
        catalog.jobs[i].status = waitsForNetwork ? .waitingNetwork
            : (Self.isPermanentFailure(error) ? .unavailable : .failed)
        catalog.jobs[i].errorMessage = waitsForNetwork ? nil : Self.message(for: error)
        catalog.jobs[i].attempt = nil
        if workers[job.id]?.attempt == job.attempt { workers[job.id] = nil }
        if waitsForNetwork, network.permits(catalog.jobs[i]) {
            networkRetries[job.id] = retries + 1
            networkRetryTasks[job.id] = Task { [weak self, retrySleep] in
                do { try await retrySleep(delays[retries]) } catch { return }
                guard let self, !Task.isCancelled, self.isReady,
                      let i = self.index(job.id), self.catalog.jobs[i].accountScope == self.accountScope,
                      !self.catalog.jobs[i].owners.isEmpty,
                      self.catalog.jobs[i].status == .waitingNetwork, self.catalog.jobs[i].attempt == nil else { return }
                self.networkRetryTasks[job.id] = nil
                guard self.network.permits(self.catalog.jobs[i]) else { return }
                self.catalog.jobs[i].status = .queued
                self.publish()
                try? await self.persist()
                self.schedule()
            }
        }
        publish()
        try? await persist()
        schedule()
    }

    private func cancelNetworkRetry(_ id: UUID) {
        networkRetryTasks.removeValue(forKey: id)?.cancel()
        networkRetries[id] = nil
    }

    /// 这类错误重试也不会成功：直接标成「不可下载」，让它和网络失败区分开。
    static func isPermanentFailure(_ error: Error) -> Bool {
        guard let offline = error as? OfflineAudioError else { return false }
        switch offline {
        case .unavailable, .needsMembership, .previewOnly, .cloudUnsupported: return true
        default: return false
        }
    }

    static func message(for error: Error) -> String {
        if let offline = error as? OfflineAudioError {
            switch offline {
            case .unavailable: return String(localized: "此歌曲或所选音质暂不可下载")
            case .needsMembership: return String(localized: "需要会员：该音质只提供试听片段，降低下载音质或开通会员后重试")
            case .previewOnly: return String(localized: "该平台只提供试听片段，无法下载整曲")
            case .cloudUnsupported: return String(localized: "云盘曲目不支持离线下载")
            case .insufficientSpace: return String(localized: "存储空间不足，请释放空间后重试")
            case .invalidAudio:
                // 服务端只给了试听片段（会员到期、该曲无高音源）——换个音质就能下。
                return String(localized: "该音质只提供试听片段，请降低下载音质后重试")
            case .checksumMismatch, .incomplete, .invalidResponse, .changedResource:
                return String(localized: "音频校验失败，请重试")
            case .busy: return String(localized: "歌曲正在使用中，请稍后重试")
            default: return String(localized: "无法保存音频，请重试")
            }
        }
        // Name the cause: the service's own refusal (risk control, region,
        // login) or the system error code. A bare "check your network" left
        // reports such as #141 with nothing to go on.
        if let api = error as? MusicAPIError, let reason = api.errorDescription {
            return String(localized: "下载失败：\(reason)")
        }
        let error = error as NSError
        if error.code == NSURLErrorCannotFindHost || error.code == NSURLErrorDNSLookupFailed { return String(localized: "无法解析音源地址，请检查网络后重试") }
        return String(localized: "下载失败（\(error.domain) \(String(error.code))），请检查网络或账号权限后重试")
    }

    private func fetchMetadata(_ job: DownloadJob) {
        guard job.accountScope == accountScope, !job.owners.isEmpty, network.permits(job), displayWorkers[job.id] == nil else { return }
        let workerID = UUID()
        displayWorkers[job.id] = (workerID, Task {
            defer { if displayWorkers[job.id]?.id == workerID { displayWorkers[job.id] = nil } }
            guard !Task.isCancelled else { return }
            await metadataFetcher(job.track, job.accountScope)
            guard !Task.isCancelled, displayWorkers[job.id]?.id == workerID else { return }
            let available = await metadata.hasDisplayData(track: job.track, scope: job.accountScope)
            guard !Task.isCancelled, displayWorkers[job.id]?.id == workerID else { return }
            if let i = index(job.id), catalog.jobs[i].accountScope == accountScope {
                catalog.jobs[i].metadataPending = !available
                publish(); try? await persist()
            }
        })
    }

    private func reconcileCompletedAssets() async {
        guard let scope = accountScope else { return }
        let available = (try? await store.availableRecords(accountScope: scope)) ?? []
        guard accountScope == scope else { return }
        let ids = Set(available.map(\.id))
        for job in catalog.jobs where job.accountScope == scope && !job.owners.isEmpty {
            guard accountScope == scope else { return }
            guard let i = index(job.id), !catalog.jobs[i].owners.isEmpty,
                  let assetID = catalog.jobs[i].assetID ?? catalog.jobs[i].descriptor?.identity.id else { continue }
            if ids.contains(assetID) {
                catalog.jobs[i].assetID = assetID
                catalog.jobs[i].status = .complete
                try? await store.retain(id: assetID, owner: job.retentionOwner)
                if index(job.id) == nil { try? await store.removeRetention(id: assetID, owner: job.retentionOwner) }
            } else if catalog.jobs[i].status == .complete {
                catalog.jobs[i].status = .failed
                catalog.jobs[i].errorMessage = String(localized: "本地文件缺失，请重新下载")
            }
        }
    }

    func refreshLibrary() async {
        let requestID = UUID()
        libraryScanID = requestID
        libraryMergedTrackIDs = []
        guard let scope = accountScope else { offlineTracks = []; return }
        let completedAtStart = Dictionary(uniqueKeysWithValues: catalog.jobs.filter {
            $0.accountScope == scope && $0.status == .complete
        }.map { ($0.id, (assetID: $0.assetID, attempt: $0.attempt)) })
        let available: [OfflineAudioRecord]
        do { available = try await store.availableRecords(accountScope: scope) }
        catch { return }
        var sizes: [Int: Int64] = [:]
        for record in available {
            sizes[record.descriptor.identity.trackID, default: 0] += max(0, record.descriptor.byteCount)
        }
        if accountScope == scope { downloadedBytes = sizes }
        var result: [OfflineLibraryTrack] = []
        for (trackID, assets) in Dictionary(grouping: available, by: { $0.descriptor.identity.trackID }) {
            guard libraryScanID == requestID, accountScope == scope, !Task.isCancelled else { return }
            if let track = await metadataReader(trackID, scope)
                ?? catalog.jobs.first(where: { $0.accountScope == scope && $0.track.id == trackID })?.track {
                result.append(.init(track: track, assets: assets))
            }
        }
        guard libraryScanID == requestID, accountScope == scope, !Task.isCancelled else { return }
        let merged = libraryMergedTrackIDs
        offlineTracks = (result.filter { !merged.contains($0.id) } + offlineTracks.filter { merged.contains($0.id) })
            .sorted(by: Self.precedes)
        let availableIDs = Set(available.map(\.id))
        var changed = false
        for i in catalog.jobs.indices where catalog.jobs[i].accountScope == scope && catalog.jobs[i].status == .complete {
            let job = catalog.jobs[i]
            // A scan can only invalidate the completed attempt it started with.
            // Downloads completed or retried during metadata reads are newer.
            if let id = job.assetID, let scanned = completedAtStart[job.id],
               scanned.assetID == id, scanned.attempt == job.attempt, !availableIDs.contains(id) {
                catalog.jobs[i].status = .failed
                catalog.jobs[i].attempt = nil
                catalog.jobs[i].errorMessage = String(localized: "本地文件缺失，请重新下载")
                changed = true
            }
            if catalog.jobs[i].metadataPending { fetchMetadata(catalog.jobs[i]) }
        }
        if changed { publish(); try? await persist() }
        await pruneCollections()
        await refreshCachedTracks()
        // Metadata outlives audio only for downloads on their way and for the
        // songs the cache holds.
        var protected = Dictionary(grouping: catalog.jobs.filter { !$0.owners.isEmpty && $0.status != .complete }, by: \.accountScope)
            .mapValues { Set($0.map(\.track.id)) }
        protected[scope, default: []].formUnion(cachedTrackIDs)
        try? await metadata.pruneUnused(audio: store, protectedTracks: protected)
    }

    func refreshCachedTracks() async {
        let ids = await cachedTracks()
        guard ids != cachedTrackIDs else { return }
        cachedTrackIDs = ids
        refreshTrackStates()
    }

    static func platformCachedTrackIDs() async -> Set<Int> {
        #if os(macOS)
        return await EngineAudioCache.shared.cachedTrackIDs()
        #else
        guard SettingsManager.shared.enableAudioCache else { return [] }
        return (try? await AudioCache.shared.cachedTrackIDs()) ?? []
        #endif
    }

    nonisolated private static func precedes(_ lhs: OfflineLibraryTrack, _ rhs: OfflineLibraryTrack) -> Bool {
        lhs.track.name.localizedStandardCompare(rhs.track.name) == .orderedAscending
    }

    /// One finished song must not rescan the library: read that song's records
    /// and merge its entry where a full refresh would have sorted it. A scan
    /// running alongside keeps the merged entry, since its snapshot may predate
    /// this song's retention, and still publishes every other song. A scan that
    /// starts later makes the merge step aside; its own snapshot covers the song.
    private func mergeLibraryEntry(trackID: Int, scope: String, fallbackTrack: Track? = nil) async {
        guard let records = try? await store.availableRecords(accountScope: scope, trackID: trackID) else { return }
        guard accountScope == scope, !Task.isCancelled else { return }
        guard !records.isEmpty else {
            libraryMergedTrackIDs.insert(trackID)
            downloadedBytes[trackID] = nil
            offlineTracks.removeAll { $0.id == trackID }
            return
        }
        let stored = await metadataReader(trackID, scope)
        guard accountScope == scope, !Task.isCancelled else { return }
        guard let track = stored ?? fallbackTrack ?? catalog.jobs.first(where: { $0.accountScope == scope && $0.track.id == trackID })?.track else { return }
        let totalBytes = records.reduce(Int64(0)) { $0 + max(0, $1.descriptor.byteCount) }
        downloadedBytes[trackID] = totalBytes
        let entry = OfflineLibraryTrack(track: track, assets: records)
        var merged = offlineTracks.filter { $0.id != trackID }
        merged.insert(entry, at: merged.firstIndex { Self.precedes(entry, $0) } ?? merged.endIndex)
        libraryMergedTrackIDs.insert(trackID)
        offlineTracks = merged
    }

    func registerBackgroundCompletion(_ completion: @escaping () -> Void) {
        backgroundCompletion = completion
        finishBackgroundEventsIfPossible()
    }

    private func finishBackgroundEventsIfPossible() {
        guard backgroundEventsDelivered, let completion = backgroundCompletion else { return }
        backgroundCompletion = nil
        backgroundEventsDelivered = false
        completion()
    }

    private func observeForeground() {
        #if os(iOS)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterForeground() }
        }
        #endif
    }

    private func monitorNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.wiredEthernet)
            let value = DownloadNetworkState(connected: path.status == .satisfied, expensive: path.isExpensive, constrained: path.isConstrained, cellular: cellular)
            Task { @MainActor in self?.setNetwork(value) }
        }
        monitor.start(queue: DispatchQueue(label: "sb.moe.kumone.download-network"))
        self.monitor = monitor
    }

    private func current(_ job: DownloadJob) -> Bool {
        guard !Task.isCancelled, let i = index(job.id) else { return false }
        return catalog.jobs[i].attempt == job.attempt && catalog.jobs[i].accountScope == accountScope && !catalog.jobs[i].owners.isEmpty
    }

    /// 平台侧已解密的本地音轨复制一份再导入，既让导入通道照常校验/转正，
    /// 也不搬走在线播放还在用的缓存文件。失败则落回常规下载。
    private func importLocalResource(_ resource: OfflineAudioResource, job: DownloadJob) async -> Bool {
        let ext = resource.descriptor.identity.format.rawValue
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("download-\(UUID().uuidString).\(ext)")
        let copied = withExtendedLifetime(resource.sharedCustomFile) {
            (try? FileManager.default.copyItem(at: resource.url, to: temporary)) != nil
        }
        guard copied else { return false }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (try? await store.importDownload(at: temporary, descriptor: resource.descriptor)) != nil else { return false }
        guard current(job) else {
            try? await store.remove(id: resource.descriptor.identity.id)
            return true
        }
        await complete(job: job, descriptor: resource.descriptor)
        // 转存本地离线库成功后，若源文件位于应用 Caches 目录（如汽水音频缓存或自定义音源缓存），立即清理释放双份占用。
        if resource.url.isFileURL,
           let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let cachesPath = cachesDir.standardizedFileURL.path
            let sourcePath = resource.url.standardizedFileURL.path
            if sourcePath.hasPrefix(cachesPath + "/") {
                try? FileManager.default.removeItem(at: resource.url)
            }
        }
        return true
    }
    private func index(_ id: UUID) -> Int? { catalog.jobs.firstIndex { $0.id == id } }
    private func index(token: String) -> Int? { catalog.jobs.firstIndex { $0.token == token } }
    private func publish() {
        jobs = catalog.jobs.filter { $0.accountScope == accountScope }.sorted { $0.createdAt > $1.createdAt }
        jobsByTrackID = Dictionary(jobs.filter { !$0.owners.isEmpty }.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        pendingJobsByTrackID = Dictionary(jobs.filter { !$0.owners.isEmpty && $0.status != .complete }.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first })
        rebuildDownloadIndex()
        collections = catalog.collections.filter { $0.accountScope == accountScope }
    }
    private func rebuildDownloadIndex() {
        offlineTracksByID = Dictionary(offlineTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        downloadedTracks = offlineTracks.filter(\.isDownloaded)
        downloadedTrackIDs = Set(downloadedTracks.map(\.id))
        downloadedTrackIDs.formUnion(jobs.filter { $0.status == .complete && !$0.owners.isEmpty }.map { $0.track.id })
        refreshTrackStates()
    }

    /// The observable state a single track's rows watch. Created on demand and
    /// seeded right away, since the previous entry is gone once its rows are.
    func trackState(for trackID: Int) -> TrackDownloadState {
        if let existing = trackStates[trackID]?.state { return existing }
        let state = TrackDownloadState(trackID: trackID)
        trackStates[trackID] = WeakTrackState(state: state)
        refresh(state)
        return state
    }

    private func refreshTrackStates() {
        var dropped: [Int] = []
        for (trackID, box) in trackStates {
            if let state = box.state { refresh(state) } else { dropped.append(trackID) }
        }
        for trackID in dropped { trackStates.removeValue(forKey: trackID) }
    }

    private func refresh(_ state: TrackDownloadState) {
        let job = pendingJobsByTrackID[state.trackID]
        // A cached copy only stands in when the network is gone; online, the
        // song's own playability decides, as it does upstream.
        let cachedOffline = network.isKnown && !network.connected && cachedTrackIDs.contains(state.trackID)
        let isOffline = offlineTracksByID[state.trackID] != nil || cachedOffline
        state.apply(.init(menuJob: jobsByTrackID[state.trackID].map { .init(id: $0.id, status: $0.status) },
                          jobID: job?.id, status: job?.status, isDownloaded: downloadedTrackIDs.contains(state.trackID),
                          isOffline: isOffline, needsNetwork: network.isKnown && !network.connected && !isOffline,
                          accountScope: accountScope))
        state.progress.apply(job.flatMap { progress.fraction(for: $0) })
    }
    private func persist() async throws {
        catalog.revision += 1
        try await persistence.save(catalog)
    }
}

@MainActor
public enum OfflineDownloadEvents {
    public static func handleBackgroundSession(identifier: String, completion: @escaping () -> Void) {
        guard identifier == BackgroundDownloadTransport.identifier else { completion(); return }
        DownloadManager.shared.registerBackgroundCompletion(completion)
        Task { await DownloadManager.shared.start() }
    }
}
