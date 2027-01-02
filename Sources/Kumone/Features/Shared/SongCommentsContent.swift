import Foundation

/// Paging, platform switching, and like state for one song's comments.
@MainActor
final class SongCommentsContent: ObservableObject {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    let songID: Int
    let threadID: String
    let pageSize: Int
    let trackTitle: String
    let trackArtistNames: String
    let trackDurationSeconds: TimeInterval
    let originPlatform: MusicPlatform

    @Published private(set) var selectedPlatform: MusicPlatform
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hot: [SongComment] = []
    @Published private(set) var latest: [SongComment] = []
    @Published private(set) var total = 0
    @Published private(set) var hasMore = false
    @Published private(set) var isLoadingMore = false
    /// Set when a later page failed; the comments already shown stay.
    @Published private(set) var loadMoreError: String?
    @Published private(set) var hasMoreHot = false
    @Published private(set) var isLoadingMoreHot = false
    @Published private(set) var loadMoreHotError: String?
    @Published private(set) var unmatchedPlatformMessage: String?
    @Published private(set) var pendingLikes: Set<Int> = []

    private let client: MusicClient
    private var nextOffset = 0
    private var nextHotOffset = 0
    private var hotIDs: Set<Int> = []
    private var latestIDs: Set<Int> = []
    private var matchedSongIDByPlatform: [MusicPlatform: Int] = [:]
    private var loadGeneration = UUID()

    private struct CachedCommentItem: Codable {
        let id: Int
        let userID: Int
        let nickname: String
        let avatarURL: String?
        let content: String
        let time: TimeInterval?
        let likedCount: Int
        let liked: Bool
        let ipLocation: String?
        let replyNickname: String?
        let replyContent: String?

        init(_ c: SongComment) {
            id = c.id; userID = c.userID; nickname = c.nickname; avatarURL = c.avatarURL
            content = c.content; time = c.time?.timeIntervalSince1970
            likedCount = c.likedCount; liked = c.liked; ipLocation = c.ipLocation
            replyNickname = c.reply?.nickname; replyContent = c.reply?.content
        }

        var comment: SongComment {
            SongComment(
                id: id, userID: userID, nickname: nickname, avatarURL: avatarURL,
                content: content, time: time.map { Date(timeIntervalSince1970: $0) },
                likedCount: likedCount, liked: liked, ipLocation: ipLocation,
                reply: replyNickname.map { SongComment.Reply(nickname: $0, content: replyContent) }
            )
        }
    }

    private struct CachedCommentsPayload: Codable {
        let targetSongID: Int
        let hot: [CachedCommentItem]
        let latest: [CachedCommentItem]
        let total: Int
        let hasMore: Bool
        let hasMoreHot: Bool
        let savedAt: TimeInterval
    }

    private var cacheScope: String { AccountStore.shared.offlineScope ?? "guest" }

    private func commentCacheKey(platform: MusicPlatform) -> String {
        let titleKey = trackTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !titleKey.isEmpty {
            let artistKey = trackArtistNames.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "\(platform.rawValue):\(titleKey)|\(artistKey)"
        }
        return "\(platform.rawValue):id:\(songID)"
    }

    private func persistCache(platform: MusicPlatform, targetSongID: Int) {
        let payload = CachedCommentsPayload(
            targetSongID: targetSongID,
            hot: hot.prefix(60).map(CachedCommentItem.init),
            latest: latest.prefix(60).map(CachedCommentItem.init),
            total: total,
            hasMore: hasMore,
            hasMoreHot: hasMoreHot,
            savedAt: Date().timeIntervalSince1970
        )
        let key = commentCacheKey(platform: platform)
        let scope = cacheScope
        guard let data = try? JSONEncoder().encode(payload) else { return }
        Task.detached(priority: .utility) {
            try? await OfflineMetadataStore.shared.saveComments(data, key: key, scope: scope)
        }
    }

    convenience init(songID: Int, pageSize: Int = 20, client: MusicClient = .shared) {
        self.init(
            songID: songID,
            trackTitle: "",
            trackArtistNames: "",
            trackDurationSeconds: 0,
            originPlatform: QQMusicAuth.shared.trackMeta(for: songID) != nil || QQMusicAuth.shared.isActivePlatform ? .qq : .netease,
            pageSize: pageSize,
            client: client
        )
    }

    init(track: Track, pageSize: Int = 20, client: MusicClient = .shared) {
        self.songID = track.id
        self.threadID = MusicAPI.songCommentThread(songID: track.id)
        self.pageSize = max(1, pageSize)
        self.trackTitle = track.name
        self.trackArtistNames = track.artistNames
        self.trackDurationSeconds = track.duration
        self.originPlatform = Self.resolveOriginPlatform(track: track)
        self.selectedPlatform = self.originPlatform
        self.matchedSongIDByPlatform = [self.originPlatform: track.id]
        self.client = client
    }

    private init(songID: Int, trackTitle: String, trackArtistNames: String, trackDurationSeconds: TimeInterval,
                 originPlatform: MusicPlatform, pageSize: Int = 20, client: MusicClient = .shared) {
        self.songID = songID
        self.threadID = MusicAPI.songCommentThread(songID: songID)
        self.pageSize = max(1, pageSize)
        self.trackTitle = trackTitle
        self.trackArtistNames = trackArtistNames
        self.trackDurationSeconds = trackDurationSeconds
        self.originPlatform = originPlatform
        self.selectedPlatform = originPlatform
        self.matchedSongIDByPlatform = [originPlatform: songID]
        self.client = client
    }

    var isEmpty: Bool { hot.isEmpty && latest.isEmpty }

    static func resolveOriginPlatform(track: Track) -> MusicPlatform {
        if let mapped = track.platformSong?.source.platform {
            return mapped
        }
        if QQMusicAuth.shared.trackMeta(for: track.id) != nil || QQMusicAuth.shared.isActivePlatform {
            return .qq
        }
        return .netease
    }

    func selectPlatform(_ platform: MusicPlatform) async {
        guard platform != selectedPlatform || phase == .idle else { return }
        loadGeneration = UUID()
        selectedPlatform = platform
        hot = []
        latest = []
        hotIDs = []
        latestIDs = []
        total = 0
        nextOffset = 0
        nextHotOffset = 0
        hasMore = false
        isLoadingMore = false
        loadMoreError = nil
        hasMoreHot = false
        isLoadingMoreHot = false
        loadMoreHotError = nil
        unmatchedPlatformMessage = nil
        await loadFirstPage(force: true)
    }

    /// Loads the first page, replacing whatever is shown. A no-op while it runs unless `force` is true.
    func loadFirstPage(force: Bool = false) async {
        if !force, phase == .loading { return }
        let gen = UUID()
        loadGeneration = gen
        let platform = selectedPlatform
        loadMoreError = nil
        loadMoreHotError = nil
        unmatchedPlatformMessage = nil

        // 先尝试从「歌词/评论缓存」秒开展示，随后再静默刷新。
        var showedCache = false
        let key = commentCacheKey(platform: platform)
        if let raw = await OfflineMetadataStore.shared.commentsData(key: key, scope: cacheScope),
           let cached = try? JSONDecoder().decode(CachedCommentsPayload.self, from: raw) {
            guard gen == loadGeneration, platform == selectedPlatform else { return }
            matchedSongIDByPlatform[platform] = cached.targetSongID
            var seenHot: Set<Int> = []
            hot = cached.hot.map(\.comment).filter { seenHot.insert($0.id).inserted }
            hotIDs = seenHot
            var seenLatest: Set<Int> = []
            latest = cached.latest.map(\.comment).filter { seenLatest.insert($0.id).inserted }
            latestIDs = seenLatest
            total = cached.total
            nextOffset = latest.count
            nextHotOffset = hot.count
            hasMore = cached.hasMore
            hasMoreHot = cached.hasMoreHot
            phase = .loaded
            showedCache = true
            // 10 分钟内缓存直接复用，非强制刷新时不重复请求。
            if !force && Date().timeIntervalSince1970 - cached.savedAt < 600 {
                return
            }
        }
        if !showedCache {
            phase = .loading
        }
        do {
            guard let targetID = try await resolveSongID(for: platform) else {
                guard gen == loadGeneration, platform == selectedPlatform else { return }
                hot = []
                latest = []
                hotIDs = []
                latestIDs = []
                total = 0
                hasMore = false
                hasMoreHot = false
                unmatchedPlatformMessage = "未在\(platform.displayName)找到该歌曲"
                phase = .loaded
                return
            }
            guard gen == loadGeneration, platform == selectedPlatform else { return }
            let page = try await fetchCommentsPage(platform: platform, targetSongID: targetID, offset: 0)
            guard gen == loadGeneration, platform == selectedPlatform else { return }
            hotIDs = []
            hot = page.hot.filter { hotIDs.insert($0.id).inserted }
            latestIDs = []
            latest = page.latest.filter { latestIDs.insert($0.id).inserted }
            total = page.total
            nextOffset = max(pageSize, latest.count)
            nextHotOffset = hot.count
            hasMore = page.more && !page.latest.isEmpty
            hasMoreHot = !hot.isEmpty && (page.total == 0 || hot.count < page.total)
            phase = .loaded
            persistCache(platform: platform, targetSongID: targetID)
        } catch is CancellationError {
            if !showedCache, gen == loadGeneration, platform == selectedPlatform {
                phase = .idle
            }
        } catch {
            if !showedCache, gen == loadGeneration, platform == selectedPlatform {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Appends the next page of hot comments, skipping ones already shown.
    func loadMoreHot() async {
        guard phase == .loaded, hasMoreHot, !isLoadingMoreHot else { return }
        let gen = loadGeneration
        let platform = selectedPlatform
        guard let targetID = matchedSongIDByPlatform[platform] else { return }
        isLoadingMoreHot = true
        loadMoreHotError = nil
        defer {
            if gen == loadGeneration, platform == selectedPlatform {
                isLoadingMoreHot = false
            }
        }
        do {
            let page = try await fetchHotCommentsPage(platform: platform, targetSongID: targetID, offset: nextHotOffset)
            guard gen == loadGeneration, platform == selectedPlatform else { return }
            let incoming = page.hot.isEmpty ? page.latest : page.hot
            let fresh = incoming.filter { hotIDs.insert($0.id).inserted }
            hot.append(contentsOf: fresh)
            if page.total > 0 { total = max(total, page.total) }
            nextHotOffset += max(pageSize, incoming.count)
            hasMoreHot = page.more && !fresh.isEmpty
            persistCache(platform: platform, targetSongID: targetID)
        } catch is CancellationError {
            return
        } catch {
            if gen == loadGeneration, platform == selectedPlatform {
                loadMoreHotError = error.localizedDescription
            }
        }
    }

    /// Appends the next page of latest comments, skipping ones already shown.
    func loadMore() async {
        guard phase == .loaded, hasMore, !isLoadingMore else { return }
        let gen = loadGeneration
        let platform = selectedPlatform
        guard let targetID = matchedSongIDByPlatform[platform] else { return }
        isLoadingMore = true
        loadMoreError = nil
        defer {
            if gen == loadGeneration, platform == selectedPlatform {
                isLoadingMore = false
            }
        }
        do {
            let page = try await fetchCommentsPage(platform: platform, targetSongID: targetID, offset: nextOffset)
            guard gen == loadGeneration, platform == selectedPlatform else { return }
            let fresh = page.latest.filter { latestIDs.insert($0.id).inserted }
            latest.append(contentsOf: fresh)
            if page.total > 0 { total = page.total }
            nextOffset += pageSize
            // A page with nothing new would only be asked for again.
            hasMore = page.more && !fresh.isEmpty
            persistCache(platform: platform, targetSongID: targetID)
        } catch is CancellationError {
            return
        } catch {
            if gen == loadGeneration, platform == selectedPlatform {
                loadMoreError = error.localizedDescription
            }
        }
    }

    /// Retries whatever failed last: the first page, or the next one.
    func retry() async {
        if case .failed = phase {
            await loadFirstPage(force: true)
        } else if loadMoreHotError != nil {
            await loadMoreHot()
        } else if loadMoreError != nil {
            await loadMore()
        }
    }

    func comment(id: Int) -> SongComment? {
        hot.first(where: { $0.id == id }) ?? latest.first(where: { $0.id == id })
    }

    /// Likes or unlikes a comment at once, and puts it back if the service
    /// refuses. Rethrows that refusal for the caller to report.
    func toggleLike(commentID: Int) async throws {
        guard selectedPlatform == .netease,
              let targetSongID = matchedSongIDByPlatform[.netease],
              !pendingLikes.contains(commentID),
              let current = comment(id: commentID) else { return }
        let like = !current.liked
        let targetThreadID = MusicAPI.songCommentThread(songID: targetSongID)
        pendingLikes.insert(commentID)
        defer { pendingLikes.remove(commentID) }
        apply(commentID: commentID, liked: like)
        do {
            try await MusicAPI.likeComment(threadID: targetThreadID, commentID: commentID, like: like, using: client)
        } catch {
            apply(commentID: commentID, liked: !like)
            throw error
        }
    }

    private func fetchCommentsPage(platform: MusicPlatform, targetSongID: Int, offset: Int) async throws -> SongCommentsPage {
        switch platform {
        case .netease:
            return try await MusicAPI.neteaseSongComments(songID: targetSongID, limit: pageSize, offset: offset, using: client)
        case .qq:
            return await QQMusicAuth.shared.fetchComments(songID: targetSongID, pagenum: offset / pageSize, pagesize: pageSize)
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            return try await ExtraPlatformRouter.shared.songComments(songID: targetSongID, limit: pageSize, offset: offset)
        }
    }

    private func fetchHotCommentsPage(platform: MusicPlatform, targetSongID: Int, offset: Int) async throws -> SongCommentsPage {
        switch platform {
        case .netease:
            return try await MusicAPI.neteaseHotComments(songID: targetSongID, limit: pageSize, offset: offset, using: client)
        case .qq:
            return await QQMusicAuth.shared.fetchComments(songID: targetSongID, pagenum: max(1, offset / pageSize), pagesize: pageSize, hotOnly: true)
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            return try await ExtraPlatformRouter.shared.songHotComments(songID: targetSongID, limit: pageSize, offset: offset)
        }
    }

    private func resolveSongID(for platform: MusicPlatform) async throws -> Int? {
        if let cached = matchedSongIDByPlatform[platform] {
            return cached
        }
        let cleanTitle = trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let cleanArtist = trackArtistNames.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullQuery = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"
        var candidates = try await searchSongs(query: fullQuery, platform: platform, limit: 8)
        if candidates.isEmpty, !cleanArtist.isEmpty {
            candidates = try await searchSongs(query: cleanTitle, platform: platform, limit: 8)
        }
        guard let best = bestMatchingTrack(in: candidates, targetTitle: cleanTitle, targetArtist: cleanArtist) else {
            return nil
        }
        matchedSongIDByPlatform[platform] = best.id
        return best.id
    }

    private func searchSongs(query: String, platform: MusicPlatform, limit: Int) async throws -> [Track] {
        switch platform {
        case .netease:
            return try await MusicAPI.search(query, type: .songs, limit: limit, offset: 0, useActivePlatform: false, using: client).songs ?? []
        case .qq:
            return await QQMusicAuth.shared.searchSongs(query: query, limit: limit)
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            return try await ExtraPlatformRouter.shared.search(query, type: .songs, limit: limit, offset: 0, platform: platform).songs ?? []
        }
    }

    private func bestMatchingTrack(in candidates: [Track], targetTitle: String, targetArtist: String) -> Track? {
        guard !candidates.isEmpty else { return nil }
        let normTitle = Self.normalizedMatchKey(targetTitle)
        let normArtist = Self.normalizedMatchKey(targetArtist)
        return candidates.max { a, b in
            score(track: a, normTitle: normTitle, normArtist: normArtist) < score(track: b, normTitle: normTitle, normArtist: normArtist)
        } ?? candidates.first
    }

    private func score(track: Track, normTitle: String, normArtist: String) -> Int {
        let title = Self.normalizedMatchKey(track.name)
        let artist = Self.normalizedMatchKey(track.artistNames)
        var s = 0
        if !normTitle.isEmpty {
            if title == normTitle { s += 100 }
            else if title.contains(normTitle) || normTitle.contains(title) { s += 45 }
        }
        if !normArtist.isEmpty, !artist.isEmpty {
            if artist == normArtist { s += 60 }
            else if artist.contains(normArtist) || normArtist.contains(artist) { s += 40 }
        }
        if trackDurationSeconds > 0, track.duration > 0, abs(trackDurationSeconds - track.duration) <= 5 {
            s += 20
        }
        return s
    }

    private static func normalizedMatchKey(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// The same comment can be both hot and latest; both rows follow.
    private func apply(commentID: Int, liked: Bool) {
        func update(_ list: inout [SongComment]) {
            for index in list.indices where list[index].id == commentID && list[index].liked != liked {
                list[index].liked = liked
                list[index].likedCount = max(0, list[index].likedCount + (liked ? 1 : -1))
            }
        }
        update(&hot)
        update(&latest)
    }
}
