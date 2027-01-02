import Foundation

/// 酷狗音乐 / 汽水音乐 / 波点音乐 的统一数据与播放路由层。
/// 将 Coda 的 `KugouMusicAPI` / `QishuiMusicAPI` / `BodianMusicAPI` 输出转换为 Antunes 原生 `MusicAPI` 模型，
/// 使所有页面（首页、精选、漫游、搜索、我的、歌单/专辑/歌手详情、播放器、离线下载、评论）无缝复用原生 UI。
@MainActor
final class ExtraPlatformRouter {
    static let shared = ExtraPlatformRouter()

    private struct Catalog: Codable {
        var songs: [Int: ProviderSong] = [:]
        var playlists: [Int: ProviderPlaylist] = [:]
        var albums: [Int: ProviderAlbum] = [:]
        var artists: [Int: ProviderArtist] = [:]
        var kugouCharts: [Int: Int] = [:]
        var bodianCharts: [Int: String] = [:]
        var qishuiCharts: [Int: Int] = [:]
    }

    private let storeURL: URL
    private var catalog = Catalog()
    private var loaded = false
    private var saveTask: Task<Void, Never>?

    var activePlatform: MusicPlatform? {
        // 内嵌「多平台推荐」时按 TaskLocal 覆盖，见 ProviderPlatformOverride。
        let platform = ProviderPlatformOverride.effectiveActive
        return platform?.isExtraPlatform == true ? platform : nil
    }

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Antunes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        storeURL = dir.appendingPathComponent("extra-platform-catalog.json")
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: storeURL),
           let decoded = try? JSONDecoder().decode(Catalog.self, from: data) {
            catalog = decoded
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = catalog
        let url = storeURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    func restore(_ track: Track) {
        guard let song = track.platformSong else { return }
        ensureLoaded()
        catalog.songs[track.id] = song
        if song.source.isExtraPlatform,
           (track.album.id > 0 && catalog.albums[track.album.id] == nil)
            || track.artists.contains(where: { catalog.artists[$0.id] == nil }) {
            _ = register(song)
        }
    }

    func song(_ id: Int) throws -> ProviderSong {
        ensureLoaded()
        guard let item = catalog.songs[id] else { throw MusicProviderError.missingTrack }
        return item
    }

    func hasSong(_ id: Int) -> Bool {
        ensureLoaded()
        return catalog.songs[id] != nil
    }

    func hasPlaylist(_ id: Int) -> Bool {
        ensureLoaded()
        return catalog.playlists[id] != nil || catalog.kugouCharts[id] != nil || catalog.bodianCharts[id] != nil || catalog.qishuiCharts[id] != nil
    }

    func hasAlbum(_ id: Int) -> Bool {
        ensureLoaded()
        return catalog.albums[id] != nil
    }

    func hasArtist(_ id: Int) -> Bool {
        ensureLoaded()
        return catalog.artists[id] != nil
    }

    private func provider(for source: ProviderSongSource) -> MusicPlatform? {
        source.isExtraPlatform ? MusicPlatform(rawValue: source.rawValue) : activePlatform
    }

    private func playlistProvider(for id: Int, item: ProviderPlaylist?) -> MusicPlatform? {
        if catalog.kugouCharts[id] != nil { return .kugou }
        if catalog.qishuiCharts[id] != nil { return .qishui }
        if catalog.bodianCharts[id] != nil { return .bodian }
        if let src = item?.source, src.isExtraPlatform { return MusicPlatform(rawValue: src.rawValue) }
        return activePlatform
    }

    func register(_ song: ProviderSong) -> Track {
        ensureLoaded()
        let provider: MusicPlatform = MusicPlatform(rawValue: song.source.rawValue) ?? (activePlatform ?? .kugou)
        let id: Int
        if song.id > 0 {
            id = song.id
        } else {
            id = PlatformMusicAPI.identifier(provider: provider, kind: "song", value: song.identityKey)
        }
        catalog.songs[id] = song

        let artists: [ArtistRef]
        if let refs = song.qishui?.artists, !refs.isEmpty {
            artists = refs.map { ref in
                let aid = PlatformMusicAPI.identifier(provider: .qishui, kind: "artist", value: ref.id)
                catalog.artists[aid] = ref
                return ArtistRef(id: aid, name: ref.name)
            }
        } else if let refs = song.bodian?.artists, !refs.isEmpty {
            artists = refs.map { ref in
                let aid = PlatformMusicAPI.identifier(provider: .bodian, kind: "artist", value: ref.id.isEmpty ? ref.name : ref.id)
                catalog.artists[aid] = ref
                return ArtistRef(id: aid, name: ref.name)
            }
        } else if let refs = song.spotify?.artists, !refs.isEmpty {
            artists = refs.map { ref in
                let aid = PlatformMusicAPI.identifier(provider: .spotify, kind: "artist", value: ref.id.isEmpty ? ref.name : ref.id)
                catalog.artists[aid] = ref
                return ArtistRef(id: aid, name: ref.name)
            }
        } else if let refs = song.appleMusic?.artists, !refs.isEmpty {
            artists = refs.map { ref in
                let aid = PlatformMusicAPI.identifier(provider: .appleMusic, kind: "artist", value: ref.id.isEmpty ? ref.name : ref.id)
                catalog.artists[aid] = ref
                return ArtistRef(id: aid, name: ref.name)
            }
        } else {
            let names = song.artists.components(separatedBy: CharacterSet(charactersIn: "/、&"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var unique: [String] = []
            var seen = Set<String>()
            for name in (names.isEmpty ? [song.artists] : names) where !name.isEmpty && seen.insert(name).inserted {
                unique.append(name)
            }
            artists = unique.map { name in
                let aid = PlatformMusicAPI.identifier(provider: provider, kind: "artist", value: name)
                if catalog.artists[aid] == nil {
                    catalog.artists[aid] = ProviderArtist(id: name, name: name, coverURL: nil, source: song.source)
                }
                return ArtistRef(id: aid, name: name)
            }
        }

        let albumID: Int
        if let qAlbumID = song.qishui?.albumID, !qAlbumID.isEmpty {
            albumID = PlatformMusicAPI.identifier(provider: .qishui, kind: "album", value: qAlbumID)
            if catalog.albums[albumID] == nil {
                catalog.albums[albumID] = ProviderAlbum(id: qAlbumID, name: song.album, artistName: song.artists, coverURL: song.coverURL, source: .qishui)
            }
        } else if let bAlbumID = song.bodian?.albumID, !bAlbumID.isEmpty {
            albumID = PlatformMusicAPI.identifier(provider: .bodian, kind: "album", value: bAlbumID)
            if catalog.albums[albumID] == nil {
                catalog.albums[albumID] = ProviderAlbum(id: bAlbumID, name: song.album, artistName: song.artists, coverURL: song.coverURL, source: .bodian)
            }
        } else if let spAlbumID = song.spotify?.albumID, !spAlbumID.isEmpty {
            albumID = PlatformMusicAPI.identifier(provider: .spotify, kind: "album", value: spAlbumID)
            if catalog.albums[albumID] == nil {
                catalog.albums[albumID] = ProviderAlbum(id: spAlbumID, name: song.album, artistName: song.artists, coverURL: song.coverURL, source: .spotify)
            }
        } else if let amAlbumID = song.appleMusic?.albumID, !amAlbumID.isEmpty {
            albumID = PlatformMusicAPI.identifier(provider: .appleMusic, kind: "album", value: amAlbumID)
            if catalog.albums[albumID] == nil {
                catalog.albums[albumID] = ProviderAlbum(id: amAlbumID, name: song.album, artistName: song.artists, coverURL: song.coverURL, source: .appleMusic)
            }
        } else if let kgAlbumID = song.kugouAlbumId, !kgAlbumID.isEmpty {
            albumID = PlatformMusicAPI.identifier(provider: .kugou, kind: "album", value: kgAlbumID)
            if catalog.albums[albumID] == nil {
                catalog.albums[albumID] = ProviderAlbum(id: kgAlbumID, name: song.album, artistName: song.artists, coverURL: song.coverURL, source: .kugou)
            }
        } else {
            albumID = 0
        }

        scheduleSave()
        return Track(
            id: id,
            song: song,
            artists: artists,
            album: AlbumRef(id: albumID, name: song.album, picUrl: song.coverURL?.absoluteString)
        )
    }

    func tracks(_ songs: [ProviderSong]) -> [Track] {
        songs.map(register)
    }

    private func playlistNumericID(_ item: ProviderPlaylist) -> Int {
        let provider: MusicPlatform = MusicPlatform(rawValue: item.source.rawValue) ?? (activePlatform ?? .kugou)
        if let qid = item.qishui?.playlistID, !qid.isEmpty {
            return PlatformMusicAPI.identifier(provider: .qishui, kind: "playlist", value: qid)
        }
        if let bid = item.bodian?.playlistID, !bid.isEmpty {
            return PlatformMusicAPI.identifier(provider: .bodian, kind: "playlist", value: bid)
        }
        if let spid = item.spotify?.playlistID, !spid.isEmpty {
            return PlatformMusicAPI.identifier(provider: .spotify, kind: "playlist", value: spid)
        }
        if let amid = item.appleMusic?.playlistID, !amid.isEmpty {
            return PlatformMusicAPI.identifier(provider: .appleMusic, kind: "playlist", value: amid)
        }
        let kgKey = item.kugouGlobalCollectionID ?? item.kugouCreateListID ?? String(item.id)
        return item.id > 0 ? item.id : PlatformMusicAPI.identifier(provider: provider, kind: "playlist", value: kgKey)
    }

    private func registerPlaylist(_ item: ProviderPlaylist, owned: Bool? = nil, liked: Bool = false) throws -> PlaylistSummary {
        ensureLoaded()
        let pid = playlistNumericID(item)
        catalog.playlists[pid] = item
        scheduleSave()

        let isOwned = owned ?? (item.isOwned == true)
        let ownerUID = isOwned || liked ? (AccountStore.shared.profile?.userId ?? 0) : 0
        let coverStr = ExtraPlatformAuthStore.shared.resolvePlaylistCoverURL(
            playlistID: pid,
            remoteURL: Self.upgradeCoverURL(item.coverURL?.absoluteString),
            isOwned: isOwned || liked
        )
        let descStr = ExtraPlatformAuthStore.shared.localPlaylistDescription(playlistID: pid) ?? (item.kugouIntro ?? "")
        let json: [String: Any] = [
            "id": pid,
            "name": liked ? "我喜欢的音乐" : item.name,
            "coverImgUrl": coverStr,
            "picUrl": coverStr,
            "trackCount": item.trackCount,
            "playCount": item.playCount ?? 0,
            "subscribed": !isOwned && !liked,
            "specialType": liked ? 5 : item.specialType,
            "creator": [
                "userId": ownerUID,
                "nickname": item.creatorName.isEmpty ? (activePlatform?.displayName ?? "") : item.creatorName,
            ],
            "description": descStr,
        ]
        return try PlatformMusicAPI.decode(PlaylistSummary.self, json)
    }

    private func albumJSON(_ item: ProviderAlbum) -> [String: Any] {
        ensureLoaded()
        let provider: MusicPlatform = MusicPlatform(rawValue: item.source.rawValue) ?? (activePlatform ?? .kugou)
        let aid = PlatformMusicAPI.identifier(provider: provider, kind: "album", value: item.id)
        catalog.albums[aid] = item
        scheduleSave()
        return [
            "id": aid,
            "name": item.name,
            "picUrl": item.coverURL?.absoluteString ?? "",
            "size": item.trackCount ?? 0,
            "publishTime": item.releaseDateMS ?? 0,
            "artist": ["id": 0, "name": item.artistName],
        ]
    }

    private func registerAlbum(_ item: ProviderAlbum) throws -> AlbumSummary {
        try PlatformMusicAPI.decode(AlbumSummary.self, albumJSON(item))
    }

    private func artistJSON(_ item: ProviderArtist) -> [String: Any] {
        ensureLoaded()
        let provider: MusicPlatform = MusicPlatform(rawValue: item.source.rawValue) ?? (activePlatform ?? .kugou)
        let aid = PlatformMusicAPI.identifier(provider: provider, kind: "artist", value: item.id.isEmpty ? item.name : item.id)
        catalog.artists[aid] = item
        scheduleSave()
        return [
            "id": aid,
            "name": item.name,
            "picUrl": item.coverURL?.absoluteString ?? "",
            "img1v1Url": item.coverURL?.absoluteString ?? "",
        ]
    }

    /// Registers a provider playlist so it can be opened with `Destination.playlist(id)`.
    /// Used by the cross-account playlist list, which reads another saved account's playlists.
    @discardableResult
    func registerProviderPlaylist(_ item: ProviderPlaylist, owned: Bool = true) throws -> PlaylistSummary {
        try registerPlaylist(item, owned: owned)
    }

    private func registerArtist(_ item: ProviderArtist) throws -> ArtistSummary {
        try PlatformMusicAPI.decode(ArtistSummary.self, artistJSON(item))
    }

    // MARK: - User Library & Favorites

    func userPlaylists() async throws -> [PlaylistSummary] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        var result: [PlaylistSummary] = []

        switch provider {
        case .kugou:
            let lists = try await KugouMusicAPI.shared.userPlaylists()
            try MusicProviderContext.shared.check(ticket)
            for item in lists {
                let isLiked = item.name == "我喜欢" || item.specialType == 5
                // 「默认收藏」是酷狗登录后自带的收藏夹，不是用户自建，归到「收藏的歌单」。
                let isDefaultCollection = item.name.trimmingCharacters(in: .whitespacesAndNewlines) == "默认收藏"
                let isOwned = !isDefaultCollection
                    && (isLiked || item.isOwned == true)
                result.append(try registerPlaylist(item, owned: isOwned, liked: isLiked))
            }
        case .qishui:
            let lists = try await QishuiMusicAPI.shared.userPlaylists()
            result = try await qishuiPlaylistSummaries(created: lists, ticket: ticket)
        case .bodian:
            let lists = try await BodianMusicAPI.shared.userPlaylists()
            try MusicProviderContext.shared.check(ticket)
            for item in lists {
                let isLiked = item.name == "我喜欢" || item.specialType == 5
                let isOwned = isLiked || item.isOwned == true || item.isSubscribed != true
                result.append(try registerPlaylist(item, owned: isOwned, liked: isLiked))
            }
        case .spotify:
            let lists = try await SpotifyMusicAPI.shared.getUserPlaylists()
            try MusicProviderContext.shared.check(ticket)
            for item in lists {
                let isLiked = item.spotify?.isLiked == true
                let isOwned = isLiked || item.isOwned == true
                result.append(try registerPlaylist(item, owned: isOwned, liked: isLiked))
            }
        case .appleMusic:
            let lists = try await AppleMusicAPI.shared.getUserPlaylists()
            try MusicProviderContext.shared.check(ticket)
            for item in lists {
                let isLiked = item.appleMusic?.isLiked == true
                let isOwned = isLiked || item.isOwned == true
                result.append(try registerPlaylist(item, owned: isOwned, liked: isLiked))
            }
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        return result
    }

    /// 把汽水的「我创建的」与「我收藏的」整理成一份曲库。
    /// created 由调用方只拉一次后传入，避免每个调用点各自重复请求 /me/playlist。
    private func qishuiPlaylistSummaries(created lists: [ProviderPlaylist], ticket: UUID) async throws -> [PlaylistSummary] {
        async let collectedTask = try? QishuiMusicAPI.shared.collectionItems(.playlist)
        let collectedRaw = await collectedTask ?? []
        try MusicProviderContext.shared.check(ticket)
        var result: [PlaylistSummary] = []
        var seenQishui = Set<String>()
        for item in lists {
            if let pid = item.qishui?.playlistID { seenQishui.insert(pid) }
            let isLiked = item.qishui?.type == 1 || item.name == "我喜欢的音乐"
            // provider 已经按名字标好 isOwned=false（抖音同步过来的收藏歌单），要沿用；
            // 只有 provider 没给时才退回 isSubscribed 推断。
            let isOwned = isLiked || (item.isOwned ?? (item.isSubscribed != true))
            result.append(try registerPlaylist(item, owned: isOwned, liked: isLiked))
        }
        for raw in collectedRaw {
            guard let item = QishuiMusicAPI.playlist(raw),
                  let pid = item.qishui?.playlistID,
                  seenQishui.insert(pid).inserted else { continue }
            result.append(try registerPlaylist(item, owned: false, liked: false))
        }
        return result
    }

    private func qishuiFavoriteSongs(from lists: [ProviderPlaylist]) async throws -> [ProviderSong] {
        guard let liked = lists.first(where: { $0.qishui?.type == 1 || $0.name == "我喜欢的音乐" }),
              let ref = liked.qishui else { return [] }
        return try await QishuiMusicAPI.shared.playlistSongs(ref)
    }

    /// 汽水一次刷新同时返回歌单与「我喜欢的音乐」曲目。
    /// 两者从同一份 /me/playlist 结果派生，避免并发重复请求触发风控后
    /// 一份成功、一份拿到空载荷，把喜欢与创建的歌单同时从「我的」抹掉。
    func qishuiLibrarySnapshot() async throws -> (playlists: [PlaylistSummary], favoriteTracks: [Track]) {
        guard activePlatform == .qishui else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let lists = try await QishuiMusicAPI.shared.userPlaylists()
        let summaries = try await qishuiPlaylistSummaries(created: lists, ticket: ticket)
        // 正常汽水账号一定有系统生成的「我喜欢的音乐」。列表有效却唯独
        // 找不到它，说明上游给了降级/过滤后的数据，不能把这当成零喜欢。
        guard lists.contains(where: { $0.qishui?.type == 1 || $0.name == "我喜欢的音乐" }) else {
            throw QishuiError.invalidResponse
        }
        let songs = try await qishuiFavoriteSongs(from: lists)
        try MusicProviderContext.shared.check(ticket)
        return (summaries, tracks(songs))
    }

    func favorites() async throws -> [Track] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]
        switch provider {
        case .kugou:
            let lists = try await KugouMusicAPI.shared.userPlaylists()
            guard let liked = lists.first(where: { $0.name == "我喜欢" || $0.specialType == 5 }) else { return [] }
            songs = try await KugouMusicAPI.shared.playlistSongs(playlist: liked)
        case .qishui:
            let lists = try await QishuiMusicAPI.shared.userPlaylists()
            songs = try await qishuiFavoriteSongs(from: lists)
        case .bodian:
            guard let liked = try await BodianMusicAPI.shared.favoritesPlaylist(),
                  let ref = liked.bodian else { return [] }
            songs = try await BodianMusicAPI.shared.playlistDetail(ref).songs
        case .spotify:
            songs = try await SpotifyMusicAPI.shared.getLikedSongs()
        case .appleMusic:
            songs = try await AppleMusicAPI.shared.getLikedSongs()
        case .netease, .qq:
            return []
        }
        try MusicProviderContext.shared.check(ticket)
        return tracks(songs)
    }

    func likedTrackIDs() async throws -> Set<Int> {
        Set(try await favorites().map(\.id))
    }

    func like(id: Int, liked: Bool) async throws {
        try await likeTrack(id: id, like: liked)
    }

    func likedAlbums() async throws -> [AlbumSummary] {
        guard let provider = activePlatform else { return [] }
        let ticket = MusicProviderContext.shared.ticket
        switch provider {
        case .kugou:
            let items = try await KugouMusicAPI.shared.collectedAlbums()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerAlbum)
        case .bodian:
            let items = try await BodianMusicAPI.shared.collectedAlbums()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerAlbum)
        case .spotify:
            let items = try await SpotifyMusicAPI.shared.getUserAlbums()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerAlbum)
        case .appleMusic:
            let items = try await AppleMusicAPI.shared.getUserAlbums()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerAlbum)
        case .qishui:
            let raw = try await QishuiMusicAPI.shared.collectionItems(.album)
            try MusicProviderContext.shared.check(ticket)
            let items = raw.compactMap { QishuiMusicAPI.albumMetadata($0) }
            return try items.map(registerAlbum)
        default:
            return []
        }
    }

    func likedArtists() async throws -> [ArtistSummary] {
        guard let provider = activePlatform else { return [] }
        let ticket = MusicProviderContext.shared.ticket
        switch provider {
        case .kugou:
            let items = try await KugouMusicAPI.shared.followedSingers()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerArtist)
        case .bodian:
            let items = try await BodianMusicAPI.shared.followedArtists()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerArtist)
        case .qishui:
            let raw = try await QishuiMusicAPI.shared.collectionItems(.artist)
            try MusicProviderContext.shared.check(ticket)
            let items = raw.compactMap { QishuiMusicAPI.artistMetadata($0) }
            return try items.map(registerArtist)
        case .appleMusic:
            let items = try await AppleMusicAPI.shared.getFollowedArtists()
            try MusicProviderContext.shared.check(ticket)
            return try items.map(registerArtist)
        default:
            return []
        }
    }

    func topLists() async throws -> [ToplistItem] {
        try await toplists()
    }

    func likeTrack(id: Int, like: Bool) async throws {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let item = try song(id)
        switch provider {
        case .kugou:
            let lists = try await KugouMusicAPI.shared.userPlaylists()
            guard let liked = lists.first(where: { $0.name == "我喜欢" || $0.specialType == 5 }) else { return }
            let listID = Int(liked.kugouCreateListID ?? "") ?? liked.id
            if like {
                try await KugouMusicAPI.shared.addSongs(listID: listID, songs: [item])
            } else {
                try await KugouMusicAPI.shared.deleteSongs(listID: listID, songs: [item])
            }
        case .qishui:
            guard let trackID = item.qishui?.trackID else { throw MusicProviderError.missingTrack }
            try await QishuiMusicAPI.shared.setLiked(trackID: trackID, liked: like)
        case .bodian:
            guard let musicID = item.bodian?.musicID else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.setLiked(musicID: musicID, liked: like)
        case .spotify:
            guard let trackID = item.spotify?.trackID else { throw MusicProviderError.missingTrack }
            try await SpotifyMusicAPI.shared.likeSong(trackID: trackID, liked: like)
        case .appleMusic:
            let cid = item.appleMusic?.catalogID.isEmpty == false ? item.appleMusic!.catalogID : (item.appleMusic?.rawID ?? "")
            guard !cid.isEmpty else { throw MusicProviderError.missingTrack }
            try await AppleMusicAPI.shared.likeSong(catalogID: cid, liked: like)
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    // MARK: - Discovery & Recommendations

    func recommendedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        return try await recommendedPlaylists(for: provider, limit: limit)
    }

    /// 推荐页的「多平台推荐」板块要按平台取数据，可能不是当前主平台。
    func recommendedPlaylists(for provider: MusicPlatform, limit: Int = 30) async throws -> [PlaylistSummary] {
        let ticket = MusicProviderContext.shared.ticket
        let lists: [ProviderPlaylist]
        switch provider {
        case .kugou:
            lists = try await KugouMusicAPI.shared.recommendPlaylists(limit: limit)
        case .qishui:
            lists = try await QishuiMusicAPI.shared.discoveryPlaylists(excluding: []).items
        case .bodian:
            lists = try await BodianMusicAPI.shared.homePlaylists()
        case .spotify:
            if let creds = ProviderPlatformOverride.homeCredentials(for: .spotify), !creds.isEmpty {
                try? SpotifyMusicAPI.shared.restore(creds)
            }
            lists = try await SpotifyMusicAPI.shared.getRecommendedPlaylists(limit: limit)
        case .appleMusic:
            let creds = ProviderPlatformOverride.homeCredentials(for: .appleMusic)
            let home = try await AppleMusicAPI.shared.getHomeDiscovery(credentials: creds)
            lists = home.sections.flatMap(\.playlists) + home.playlists
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        try MusicProviderContext.shared.check(ticket)
        return try lists.prefix(limit).map { try registerPlaylist($0) }
    }

    func toplists() async throws -> [ToplistItem] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        ensureLoaded()

        switch provider {
        case .kugou:
            let lists = try await KugouMusicAPI.shared.topLists(limit: 30)
            try MusicProviderContext.shared.check(ticket)
            return try lists.map { item in
                let pid = PlatformMusicAPI.identifier(provider: .kugou, kind: "rank", value: String(item.id))
                catalog.kugouCharts[pid] = item.id
                let pl = ProviderPlaylist(id: pid, name: item.name, coverURL: item.coverURL, trackCount: 0, source: .kugou)
                catalog.playlists[pid] = pl
                scheduleSave()
                return try PlatformMusicAPI.decode(ToplistItem.self, [
                    "id": pid,
                    "name": item.name,
                    "coverImgUrl": item.coverURL?.absoluteString ?? "",
                    "updateFrequency": item.updateFrequency,
                    "trackCount": 0,
                ])
            }
        case .qishui:
            let lists = try await QishuiMusicAPI.shared.charts()
            try MusicProviderContext.shared.check(ticket)
            return try lists.map { item in
                let summary = try registerPlaylist(item)
                if let chartID = Int(item.qishui?.playlistID ?? "") ?? (item.id > 0 ? item.id : nil) {
                    catalog.qishuiCharts[summary.id] = chartID
                    scheduleSave()
                }
                return try PlatformMusicAPI.decode(ToplistItem.self, [
                    "id": summary.id,
                    "name": summary.name,
                    "coverImgUrl": summary.coverURL ?? "",
                    "updateFrequency": "",
                    "trackCount": summary.trackCount,
                ])
            }
        case .bodian:
            let lists = try await BodianMusicAPI.shared.charts()
            try MusicProviderContext.shared.check(ticket)
            return try lists.map { chart in
                let pl = chart.playlist
                let bid = pl.bodian?.playlistID ?? String(pl.id)
                let pid = PlatformMusicAPI.identifier(provider: .bodian, kind: "rank", value: bid)
                catalog.bodianCharts[pid] = bid
                catalog.playlists[pid] = pl
                scheduleSave()
                return try PlatformMusicAPI.decode(ToplistItem.self, [
                    "id": pid,
                    "name": pl.name,
                    "coverImgUrl": pl.coverURL?.absoluteString ?? "",
                    "updateFrequency": "",
                    "trackCount": pl.trackCount,
                ])
            }
        case .spotify, .appleMusic:
            return []
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    func recommendations(fm: Bool = false) async throws -> [Track] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]
        switch provider {
        case .kugou:
            songs = fm ? try await KugouMusicAPI.shared.personalFM() : try await KugouMusicAPI.shared.everydayRecommend()
        case .qishui:
            if fm {
                let state = QishuiMusicAPI.shared.feedState(.scene(.defaultRecommendation))
                songs = try await QishuiMusicAPI.shared.feedPage(state).songs
            } else {
                songs = []
            }
        case .bodian:
            songs = fm ? try await BodianMusicAPI.shared.personalFM() : try await BodianMusicAPI.shared.homeSongs()
        case .spotify:
            songs = fm ? try await SpotifyMusicAPI.shared.getPersonalFM() : try await SpotifyMusicAPI.shared.getDailySongs()
        case .appleMusic:
            songs = fm ? try await AppleMusicAPI.shared.getPersonalFM() : try await AppleMusicAPI.shared.getDailySongs()
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        try MusicProviderContext.shared.check(ticket)
        return tracks(songs)
    }

    func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        if activePlatform == .kugou {
            return try await KugouMusicAPI.shared.newAlbums(limit: limit).map(registerAlbum)
        }
        if activePlatform == .spotify {
            return try await SpotifyMusicAPI.shared.getNewAlbums(limit: limit, offset: offset).map(registerAlbum)
        }
        if activePlatform == .appleMusic {
            return try await AppleMusicAPI.shared.getHomeDiscovery().albums.prefix(limit).map(registerAlbum)
        }
        return []
    }

    func topArtists(limit: Int = 50) async throws -> [ArtistSummary] {
        guard activePlatform == .kugou else { return [] }
        return try await KugouMusicAPI.shared.hotSingers(limit: limit).map(registerArtist)
    }

    // MARK: - Detail Pages

    func playlistDetail(id: Int, sourcePlatform: MusicPlatform? = nil, ownerCredentials: [String: String]? = nil) async throws -> MusicAPI.PlaylistDetailResponse {
        ensureLoaded()
        let registered = catalog.playlists[id]
        let item = registered.flatMap { entry in
            sourcePlatform == nil || entry.source.platform == sourcePlatform ? entry : nil
        }
        guard let provider = sourcePlatform ?? playlistProvider(for: id, item: item) else {
            throw MusicProviderError.unsupported
        }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]

        switch provider {
        case .kugou:
            if let rankID = catalog.kugouCharts[id] {
                songs = try await KugouMusicAPI.shared.rankSongs(rankID: rankID)
            } else if let item {
                let api = (ownerCredentials ?? ProviderPlatformOverride.homeCredentials(for: .kugou))
                    .map { KugouMusicAPI(playlistCredentials: $0) } ?? .shared
                songs = try await api.playlistSongs(playlist: item)
            } else {
                throw MusicProviderError.missingTrack
            }
        case .qishui:
            if let chartID = catalog.qishuiCharts[id] {
                songs = try await QishuiMusicAPI.shared.chartEntries(id: chartID).map(\.song)
            } else if let ref = item?.qishui {
                songs = try await QishuiMusicAPI.shared.playlistSongs(ref, credentials: ownerCredentials)
            } else if let item, item.source == .qishui, item.id > 0 {
                catalog.qishuiCharts[id] = item.id
                scheduleSave()
                songs = try await QishuiMusicAPI.shared.chartEntries(id: item.id).map(\.song)
            } else {
                throw MusicProviderError.missingTrack
            }
        case .bodian:
            if let chartID = catalog.bodianCharts[id] {
                songs = try await BodianMusicAPI.shared.chartSongs(chartID)
            } else if let ref = item?.bodian {
                let creds = ownerCredentials ?? ProviderPlatformOverride.homeCredentials(for: .bodian)
                songs = try await BodianMusicAPI.shared.playlistDetail(ref, account: creds).songs
            } else {
                throw MusicProviderError.missingTrack
            }
        case .spotify:
            if let creds = ownerCredentials ?? ProviderPlatformOverride.homeCredentials(for: .spotify), !creds.isEmpty {
                try? SpotifyMusicAPI.shared.restore(creds)
            }
            if let ref = item?.spotify {
                songs = try await SpotifyMusicAPI.shared.getPlaylistDetail(playlistID: ref.playlistID, isLiked: ref.isLiked).songs
            } else {
                throw MusicProviderError.missingTrack
            }
        case .appleMusic:
            let creds = ownerCredentials ?? ProviderPlatformOverride.homeCredentials(for: .appleMusic)
            if let ref = item?.appleMusic {
                songs = try await AppleMusicAPI.shared.getPlaylistDetail(playlistID: ref.playlistID, credentials: creds).songs
            } else {
                throw MusicProviderError.missingTrack
            }
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        try MusicProviderContext.shared.check(ticket)
        let mapped = tracks(songs)
        let trackJSONs: [[String: Any]] = mapped.compactMap { track in
            guard let data = try? JSONEncoder().encode(track),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        let name = item?.name ?? provider.displayName
        let isLiked = name == "我喜欢" || name == "我喜欢的音乐" || item?.qishui?.type == 1 || item?.spotify?.isLiked == true || item?.appleMusic?.isLiked == true
        let isOwned = (item?.isOwned == true) || isLiked
        let ownerUID = isOwned ? (AccountStore.shared.profile?.userId ?? 0) : 0
        let resolvedCover = ExtraPlatformAuthStore.shared.resolvePlaylistCoverURL(
            playlistID: id,
            remoteURL: Self.upgradeCoverURL(isOwned ? item?.coverURL?.absoluteString : (item?.coverURL?.absoluteString ?? mapped.first?.album.picUrl)),
            isOwned: isOwned
        )
        let resolvedDesc = ExtraPlatformAuthStore.shared.localPlaylistDescription(playlistID: id) ?? (item?.kugouIntro ?? "")
        let playlistObj: [String: Any] = [
            "id": id,
            "name": isLiked ? "我喜欢的音乐" : name,
            "coverImgUrl": resolvedCover,
            "description": resolvedDesc,
            "trackCount": mapped.count,
            "playCount": item?.playCount ?? 0,
            "subscribed": !isOwned,
            "specialType": isLiked ? 5 : 0,
            "creator": [
                "userId": ownerUID,
                "nickname": (item?.creatorName.isEmpty == false ? item!.creatorName : provider.displayName),
            ],
            "tracks": trackJSONs,
        ]
        return try PlatformMusicAPI.decode(MusicAPI.PlaylistDetailResponse.self, ["playlist": playlistObj])
    }

    private static func upgradeCoverURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return raw }
        if raw.contains("kugou.com/") || raw.contains("kgimg.com/") {
            return KugouMusicAPI.normalizeURL(raw)
        }
        if raw.contains("kuwo.cn/") {
            return BodianMusicAPI.coverURL(raw)?.absoluteString ?? raw
        }
        if raw.contains("douyinpic.com/") {
            return QishuiMusicAPI.imageURL(raw)
        }
        return raw
    }

    func album(id: Int) async throws -> AlbumDetailResponse {
        ensureLoaded()
        guard let item = catalog.albums[id], let provider = provider(for: item.source) else { throw MusicProviderError.missingTrack }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]
        switch provider {
        case .kugou:
            songs = try await KugouMusicAPI.shared.albumSongs(album: item)
        case .qishui:
            songs = try await QishuiMusicAPI.shared.albumDetail(item.id).2
        case .bodian:
            songs = try await BodianMusicAPI.shared.albumDetail(item.id).songs
        case .spotify:
            if let creds = ProviderPlatformOverride.homeCredentials(for: .spotify), !creds.isEmpty {
                try? SpotifyMusicAPI.shared.restore(creds)
            }
            songs = try await SpotifyMusicAPI.shared.getAlbumDetail(id: item.id).songs
        case .appleMusic:
            let creds = ProviderPlatformOverride.homeCredentials(for: .appleMusic)
            songs = try await AppleMusicAPI.shared.getAlbumDetail(id: item.id, credentials: creds).songs
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        try MusicProviderContext.shared.check(ticket)
        let mapped = tracks(songs)
        let songJSONs: [[String: Any]] = mapped.compactMap { track in
            guard let data = try? JSONEncoder().encode(track),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        let albumObj: [String: Any] = [
            "id": id,
            "name": item.name,
            "picUrl": item.coverURL?.absoluteString ?? mapped.first?.album.picUrl ?? "",
            "description": "",
            "size": mapped.count,
            "artist": ["id": 0, "name": item.artistName],
        ]
        return try PlatformMusicAPI.decode(AlbumDetailResponse.self, ["album": albumObj, "songs": songJSONs])
    }

    func artistPlatform(_ id: Int) -> MusicPlatform? {
        ensureLoaded()
        guard let item = catalog.artists[id] else { return nil }
        return provider(for: item.source)
    }

    func artist(id: Int) async throws -> MusicAPI.ArtistResponse {
        ensureLoaded()
        guard let item = catalog.artists[id], let provider = provider(for: item.source) else { throw MusicProviderError.missingTrack }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]
        switch provider {
        case .kugou:
            var authorID = item.id
            if item.id == item.name {
                let matches = try await KugouMusicAPI.shared.searchArtists(keyword: item.name)
                authorID = matches.first { $0.name == item.name && Int64($0.id) != nil }?.id ?? ""
            }
            var results: [ProviderSong] = []
            if !authorID.isEmpty {
                results = try await KugouMusicAPI.shared.artistSongs(authorID: authorID, limit: 100)
            }
            if results.isEmpty {
                try Task.checkCancellation()
                let candidates = try await KugouMusicAPI.shared.searchSongs(keyword: item.name, limit: 50)
                results = candidates.filter { song in
                    song.artists.components(separatedBy: CharacterSet(charactersIn: "/、&"))
                        .contains { $0.trimmingCharacters(in: .whitespaces) == item.name }
                }
            }
            songs = results
        case .qishui:
            songs = try await QishuiMusicAPI.shared.artistDetail(item.id).1
        case .bodian:
            let resolvedID = try await resolveBodianArtistID(catalogID: id, item: item)
            songs = try await BodianMusicAPI.shared.artistDetail(resolvedID).songs
        case .spotify:
            if let creds = ProviderPlatformOverride.homeCredentials(for: .spotify), !creds.isEmpty {
                try? SpotifyMusicAPI.shared.restore(creds)
            }
            songs = try await SpotifyMusicAPI.shared.getArtistDetail(id: item.id).songs
        case .appleMusic:
            let creds = ProviderPlatformOverride.homeCredentials(for: .appleMusic)
            songs = try await AppleMusicAPI.shared.getArtistDetail(id: item.id, credentials: creds).songs
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
        try MusicProviderContext.shared.check(ticket)
        let mapped = tracks(songs)
        let songJSONs: [[String: Any]] = mapped.compactMap { track in
            guard let data = try? JSONEncoder().encode(track),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        let artistObj: [String: Any] = [
            "id": id,
            "name": item.name,
            "picUrl": item.coverURL?.absoluteString ?? mapped.first?.album.picUrl ?? "",
            "img1v1Url": item.coverURL?.absoluteString ?? "",
            "briefDesc": "",
        ]
        return try PlatformMusicAPI.decode(MusicAPI.ArtistResponse.self, ["artist": artistObj, "hotSongs": songJSONs])
    }

    func artistAlbums(id: Int, limit: Int = 30, offset: Int = 0) async throws -> MusicAPI.ArtistAlbumsResponse {
        ensureLoaded()
        guard let item = catalog.artists[id], let provider = provider(for: item.source) else {
            return try PlatformMusicAPI.decode(MusicAPI.ArtistAlbumsResponse.self, ["hotAlbums": [], "more": false])
        }
        let ticket = MusicProviderContext.shared.ticket
        let albums: [ProviderAlbum]
        let hasMore: Bool
        switch provider {
        case .kugou:
            albums = try await KugouMusicAPI.shared.searchAlbums(keyword: item.name, limit: limit)
            hasMore = false
        case .qishui:
            let content = try await QishuiMusicAPI.shared.artistContent(item.id, kind: .albums, limit: limit, offset: offset)
            albums = content.items.compactMap { QishuiMusicAPI.albumMetadata($0) }
            hasMore = content.hasMore && !albums.isEmpty
        case .bodian:
            let resolvedID = try await resolveBodianArtistID(catalogID: id, item: item)
            let page = try await BodianMusicAPI.shared.artistAlbums(resolvedID, limit: limit, offset: offset)
            albums = page.albums
            hasMore = page.hasMore && !albums.isEmpty
        case .spotify:
            albums = try await SpotifyMusicAPI.shared.getArtistAlbums(id: item.id, limit: limit, offset: offset)
            hasMore = albums.count >= limit
        case .appleMusic:
            albums = offset == 0 ? (try await AppleMusicAPI.shared.getArtistDetail(id: item.id).albums) : []
            hasMore = false
        case .netease, .qq:
            albums = []
            hasMore = false
        }
        try MusicProviderContext.shared.check(ticket)
        return try PlatformMusicAPI.decode(MusicAPI.ArtistAlbumsResponse.self, [
            "hotAlbums": albums.map(albumJSON),
            "more": hasMore,
        ])
    }

    func artistSongs(id: Int, limit: Int = 50, offset: Int = 0) async throws -> MusicAPI.ArtistSongsResponse {
        ensureLoaded()
        guard let item = catalog.artists[id], let provider = provider(for: item.source) else {
            return MusicAPI.ArtistSongsResponse(songs: [], more: false)
        }
        let ticket = MusicProviderContext.shared.ticket
        let songs: [ProviderSong]
        let hasMore: Bool
        switch provider {
        case .kugou:
            let page = max(1, offset / max(1, min(limit, 30)) + 1)
            songs = try await KugouMusicAPI.shared.artistSongs(authorID: item.id, page: page, limit: min(limit, 50))
            hasMore = songs.count >= 20
        case .qishui:
            let content = try await QishuiMusicAPI.shared.artistContent(item.id, kind: .tracks, limit: limit, offset: offset)
            songs = content.items.compactMap(QishuiMusicAPI.song)
            hasMore = content.hasMore && !songs.isEmpty
        case .bodian:
            let resolvedID = try await resolveBodianArtistID(catalogID: id, item: item)
            let page = try await BodianMusicAPI.shared.artistSongs(resolvedID, limit: limit, offset: offset)
            songs = page.songs
            hasMore = page.hasMore && !songs.isEmpty
        case .spotify:
            songs = offset == 0 ? (try await SpotifyMusicAPI.shared.getArtistDetail(id: item.id).songs) : []
            hasMore = false
        case .appleMusic:
            songs = offset == 0 ? (try await AppleMusicAPI.shared.getArtistDetail(id: item.id).songs) : []
            hasMore = false
        case .netease, .qq:
            songs = []
            hasMore = false
        }
        try MusicProviderContext.shared.check(ticket)
        return MusicAPI.ArtistSongsResponse(songs: tracks(songs), more: hasMore)
    }

    private func resolveBodianArtistID(catalogID: Int, item: ProviderArtist) async throws -> String {
        if !item.id.isEmpty && item.id != item.name {
            return item.id
        }
        let matches = try await BodianMusicAPI.shared.searchArtists(keyword: item.name, limit: 10, offset: 0).artists
        let matched = matches.first { $0.name == item.name && !$0.id.isEmpty }
            ?? matches.first { !$0.id.isEmpty }
        guard let matched else { return item.id }
        catalog.artists[catalogID] = ProviderArtist(
            id: matched.id,
            name: item.name,
            coverURL: item.coverURL ?? matched.coverURL,
            source: .bodian
        )
        return matched.id
    }

    // MARK: - Search

    func search(_ keyword: String, type: MusicAPI.SearchType, limit: Int, offset: Int, platform: MusicPlatform? = nil) async throws -> MusicAPI.SearchResult {
        guard let provider = platform ?? activePlatform, provider.isExtraPlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let page = max(1, offset / max(1, limit) + 1)
        var payload: [String: Any] = [:]

        switch type {
        case .songs:
            let songs: [ProviderSong]
            switch provider {
            case .kugou: songs = try await KugouMusicAPI.shared.searchSongs(keyword: keyword, limit: limit)
            case .qishui: songs = try await QishuiMusicAPI.shared.search(keyword: keyword, type: .songs, limit: limit, offset: offset).songs
            case .bodian: songs = try await BodianMusicAPI.shared.searchSongs(keyword: keyword, limit: limit, offset: offset).songs
            case .spotify: songs = try await SpotifyMusicAPI.shared.searchSongs(keyword: keyword, limit: limit, offset: offset)
            case .appleMusic: songs = try await AppleMusicAPI.shared.search(keyword: keyword, limit: limit, offset: offset).songs
            default: songs = []
            }
            try MusicProviderContext.shared.check(ticket)
            let mapped = tracks(songs)
            payload["songs"] = mapped.compactMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
            payload["songCount"] = mapped.count
        case .playlists:
            let lists: [ProviderPlaylist]
            switch provider {
            case .kugou: lists = try await KugouMusicAPI.shared.searchPlaylists(keyword: keyword, page: page, limit: limit)
            case .qishui: lists = try await QishuiMusicAPI.shared.search(keyword: keyword, type: .playlists, limit: limit, offset: offset).playlists
            case .bodian: lists = try await BodianMusicAPI.shared.searchPlaylists(keyword: keyword, limit: limit, offset: offset).playlists
            case .spotify: lists = offset == 0 ? (try await SpotifyMusicAPI.shared.searchPlaylists(keyword: keyword)) : []
            case .appleMusic: lists = try await AppleMusicAPI.shared.search(keyword: keyword, limit: limit, offset: offset).playlists
            default: lists = []
            }
            try MusicProviderContext.shared.check(ticket)
            let mapped = try lists.map { try registerPlaylist($0) }
            payload["playlists"] = mapped.compactMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
            payload["playlistCount"] = mapped.count
        case .albums:
            let albums: [ProviderAlbum]
            switch provider {
            case .kugou: albums = try await KugouMusicAPI.shared.searchAlbums(keyword: keyword, limit: limit)
            case .qishui: albums = try await QishuiMusicAPI.shared.search(keyword: keyword, type: .albums, limit: limit, offset: offset).albums
            case .bodian: albums = try await BodianMusicAPI.shared.searchAlbums(keyword: keyword, limit: limit, offset: offset).albums
            case .appleMusic: albums = try await AppleMusicAPI.shared.search(keyword: keyword, limit: limit, offset: offset).albums
            default: albums = []
            }
            try MusicProviderContext.shared.check(ticket)
            payload["albums"] = albums.map(albumJSON)
            payload["albumCount"] = albums.count
        case .artists:
            let artists: [ProviderArtist]
            switch provider {
            case .kugou: artists = try await KugouMusicAPI.shared.searchArtists(keyword: keyword, limit: limit)
            case .qishui: artists = try await QishuiMusicAPI.shared.search(keyword: keyword, type: .artists, limit: limit, offset: offset).artists
            case .bodian: artists = try await BodianMusicAPI.shared.searchArtists(keyword: keyword, limit: limit, offset: offset).artists
            case .appleMusic: artists = try await AppleMusicAPI.shared.search(keyword: keyword, limit: limit, offset: offset).artists
            default: artists = []
            }
            try MusicProviderContext.shared.check(ticket)
            payload["artists"] = artists.map(artistJSON)
            payload["artistCount"] = artists.count
        }
        return try PlatformMusicAPI.decode(MusicAPI.SearchResult.self, payload)
    }

    // MARK: - Playback & Lyrics & Comments

    func songURLs(ids: [Int], level: String, forDownload: Bool = false) async throws -> [SongURLData] {
        let ticket = MusicProviderContext.shared.ticket
        let requestedQuality = AudioQuality(rawValue: level)
        let providerQuality: ProviderAudioQuality = {
            switch requestedQuality {
            case .standard: return .standard
            case .higher: return .higher
            case .exhigh: return .exhigh
            case .lossless: return .lossless
            case .hires, .jyeffect, .sky, .jymaster: return .hires
            case nil: return .exhigh
            }
        }()

        var result: [SongURLData] = []
        for id in ids {
            let item = try song(id)
            guard let provider = provider(for: item.source) else { throw MusicProviderError.unsupported }
            switch provider {
            case .qishui:
                guard let trackID = item.qishui?.trackID else { throw MusicProviderError.missingTrack }
                let resource: QishuiMusicAPI.PlaybackResource? = if forDownload { try await QishuiMusicAPI.shared.playback(trackID: trackID, quality: requestedQuality) }
                               else { try? await QishuiMusicAPI.shared.playback(trackID: trackID, quality: requestedQuality) }
                try MusicProviderContext.shared.check(ticket)
                var obj: [String: Any] = [
                    "id": id,
                    "time": resource?.durationMS ?? Int(item.duration * 1000),
                    "code": resource == nil ? 404 : 200,
                    "br": resource?.bitrate ?? 0,
                    "size": resource?.size ?? 0,
                ]
                obj["url"] = resource?.url
                obj["type"] = resource?.format
                obj["level"] = resource?.level.rawValue
                result.append(try PlatformMusicAPI.decode(SongURLData.self, obj))
            case .bodian:
                guard let ref = item.bodian else { throw MusicProviderError.missingTrack }
                let resource: BodianMusicAPI.PlaybackResource? = if forDownload { try await BodianMusicAPI.shared.playback(ref, quality: requestedQuality) }
                               else { try? await BodianMusicAPI.shared.playback(ref, quality: requestedQuality) }
                try MusicProviderContext.shared.check(ticket)
                var obj: [String: Any] = [
                    "id": id,
                    "time": resource?.durationMS ?? Int(item.duration * 1000),
                    "code": resource == nil ? 404 : 200,
                    "br": resource?.bitrate ?? 0,
                ]
                obj["url"] = resource?.url
                obj["type"] = resource?.format
                obj["level"] = resource?.quality.rawValue
                result.append(try PlatformMusicAPI.decode(SongURLData.self, obj))
            case .kugou:
                let url: String?
                var actualLevel: String?
                var isPreview = false
                var refusal: Error?
                if item.kugouCloud != nil {
                    url = try await KugouMusicAPI.shared.userCloudURL(song: item)
                } else {
                    let resolved = try await KugouMusicAPI.shared.playback(song: item, quality: providerQuality, allowPreview: !forDownload)
                    url = resolved.result?.url
                    actualLevel = resolved.result?.quality?.rawValue
                    isPreview = resolved.result?.isPreview == true
                    refusal = resolved.refusal
                }
                try MusicProviderContext.shared.check(ticket)
                if url == nil, ids.count == 1, let refusal { throw refusal }
                let inferredExt: String? = {
                    if let url, let ext = URL(string: url)?.pathExtension.lowercased(), !ext.isEmpty {
                        return ext
                    }
                    if actualLevel == "lossless" || actualLevel == "hires" { return "flac" }
                    return nil
                }()
                var obj: [String: Any] = [
                    "id": id,
                    "time": Int(item.duration * 1000),
                    "code": url == nil ? 404 : 200,
                ]
                obj["url"] = url
                obj["type"] = inferredExt
                obj["level"] = actualLevel
                if isPreview { obj["freeTrialInfo"] = [String: Int]() }
                result.append(try PlatformMusicAPI.decode(SongURLData.self, obj))
            case .spotify, .appleMusic:
                let obj: [String: Any] = ["id": id, "time": Int(item.duration * 1000), "code": 404]
                result.append(try PlatformMusicAPI.decode(SongURLData.self, obj))
            case .netease, .qq:
                throw MusicProviderError.unsupported
            }
        }
        return result
    }

    func lyric(id: Int) async throws -> LyricResponse {
        let ticket = MusicProviderContext.shared.ticket
        let item = try song(id)
        guard let provider = provider(for: item.source) else { throw MusicProviderError.unsupported }
        switch provider {
        case .qishui:
            guard let trackID = item.qishui?.trackID else { throw MusicProviderError.missingTrack }
            let resp = try await QishuiMusicAPI.shared.lyric(trackID: trackID)
            try MusicProviderContext.shared.check(ticket)
            return resp
        case .bodian:
            guard let musicID = item.bodian?.musicID else { throw MusicProviderError.missingTrack }
            let resp = try await BodianMusicAPI.shared.lyric(musicID: musicID)
            try MusicProviderContext.shared.check(ticket)
            return resp
        case .kugou:
            let raw = await KugouMusicAPI.shared.lyric(song: item)
            try MusicProviderContext.shared.check(ticket)
            return try PlatformMusicAPI.decode(LyricResponse.self, ["lrc": ["lyric": raw], "nolyric": raw.isEmpty])
        case .spotify:
            guard let trackID = item.spotify?.trackID else { throw MusicProviderError.missingTrack }
            let raw = (try? await SpotifyMusicAPI.shared.getLyrics(trackID: trackID)) ?? ""
            try MusicProviderContext.shared.check(ticket)
            return try PlatformMusicAPI.decode(LyricResponse.self, ["lrc": ["lyric": raw], "nolyric": raw.isEmpty])
        case .appleMusic:
            let rawID = item.appleMusic?.rawID ?? ""
            let catalogID = item.appleMusic?.catalogID ?? ""
            guard !rawID.isEmpty || !catalogID.isEmpty else { throw MusicProviderError.missingTrack }
            let parsed = (try? await AppleMusicAPI.shared.getLyrics(rawID: rawID, catalogID: catalogID)) ?? (lrc: "", yrc: "")
            try MusicProviderContext.shared.check(ticket)
            var payload: [String: Any] = ["lrc": ["lyric": parsed.lrc], "nolyric": parsed.lrc.isEmpty]
            if !parsed.yrc.isEmpty {
                payload["yrc"] = ["lyric": parsed.yrc]
            }
            return try PlatformMusicAPI.decode(LyricResponse.self, payload)
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    func songComments(songID: Int, limit: Int, offset: Int) async throws -> SongCommentsPage {
        ensureLoaded()
        let ticket = MusicProviderContext.shared.ticket
        let item = try song(songID)
        guard let provider = provider(for: item.source) else { throw MusicProviderError.unsupported }
        let encodeSongComment: (SongComment) -> [String: Any] = { c in
            [
                "commentId": c.id,
                "content": c.content,
                "time": Int64((c.time?.timeIntervalSince1970 ?? 0) * 1000),
                "likedCount": c.likedCount,
                "liked": c.liked,
                "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL ?? ""],
            ]
        }
        switch provider {
        case .qishui:
            guard let trackID = item.qishui?.trackID else { throw MusicProviderError.missingTrack }
            if offset == 0 {
                async let hotTask = try? QishuiMusicAPI.shared.comments(trackID: trackID, sort: .hot, offset: 0, limit: limit)
                async let latestTask = try? QishuiMusicAPI.shared.comments(trackID: trackID, sort: .latest, offset: 0, limit: limit)
                let (hotPage, latestPage) = await (hotTask, latestTask)
                try MusicProviderContext.shared.check(ticket)
                let hotList = (hotPage?.hot.isEmpty == false ? hotPage!.hot : (hotPage?.latest ?? []))
                let latestList = (latestPage?.latest.isEmpty == false ? latestPage!.latest : (latestPage?.hot ?? []))
                let total = max(hotPage?.total ?? 0, latestPage?.total ?? 0)
                return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                    "hotComments": hotList.map(encodeSongComment),
                    "comments": latestList.map(encodeSongComment),
                    "total": total,
                    "more": latestPage?.more ?? false,
                ])
            } else {
                let page = try await QishuiMusicAPI.shared.comments(trackID: trackID, sort: .latest, offset: offset, limit: limit)
                try MusicProviderContext.shared.check(ticket)
                return page
            }
        case .bodian:
            guard let musicID = item.bodian?.musicID else { throw MusicProviderError.missingTrack }
            let encodeBodian: ([BodianMusicAPI.Comment]) -> [[String: Any]] = { list in
                list.map { c in
                    [
                        "commentId": c.id,
                        "content": c.content,
                        "time": Int64(c.time.timeIntervalSince1970 * 1000),
                        "likedCount": c.likedCount,
                        "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL?.absoluteString ?? ""],
                    ]
                }
            }
            if offset == 0 {
                async let hotTask = try? BodianMusicAPI.shared.comments(musicID: musicID, sort: .hot, page: 1)
                async let latestTask = try? BodianMusicAPI.shared.comments(musicID: musicID, sort: .latest, page: 1)
                let (hotPage, latestPage) = await (hotTask, latestTask)
                try MusicProviderContext.shared.check(ticket)
                let total = max(hotPage?.total ?? 0, latestPage?.total ?? 0)
                return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                    "hotComments": encodeBodian(hotPage?.comments ?? []),
                    "comments": encodeBodian(latestPage?.comments ?? []),
                    "total": total,
                    "more": latestPage?.more ?? false,
                ])
            } else {
                let pageNum = offset / BodianMusicAPI.commentPageSize + 1
                let page = try await BodianMusicAPI.shared.comments(musicID: musicID, sort: .latest, page: pageNum)
                try MusicProviderContext.shared.check(ticket)
                return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                    "hotComments": [],
                    "comments": encodeBodian(page.comments),
                    "total": page.total,
                    "more": page.more,
                ])
            }
        case .kugou:
            let pageNum = offset / max(1, limit) + 1
            let commentTargetID = [item.kugouMixSongID, item.kugouAlbumAudioId]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { (Int64($0) ?? 0) > 0 } ?? ""
            let page = try await KugouMusicAPI.shared.comments(mixSongID: commentTargetID, hash: item.kugouHash, page: pageNum, limit: limit)
            try MusicProviderContext.shared.check(ticket)
            let mapped: [[String: Any]] = page.comments.map { c in
                [
                    "commentId": c.id,
                    "content": c.content,
                    "time": Int64(c.time.timeIntervalSince1970 * 1000),
                    "likedCount": c.likedCount,
                    "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL?.absoluteString ?? ""],
                ]
            }
            let total = max(page.total, mapped.count)
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": offset == 0 ? Array(mapped.prefix(15)) : [],
                "comments": mapped,
                "total": total,
                "more": offset + mapped.count < total && !mapped.isEmpty,
            ])
        case .spotify, .appleMusic:
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": [],
                "comments": [],
                "total": 0,
                "more": false,
            ])
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    func songHotComments(songID: Int, limit: Int, offset: Int) async throws -> SongCommentsPage {
        ensureLoaded()
        let ticket = MusicProviderContext.shared.ticket
        let item = try song(songID)
        guard let provider = provider(for: item.source) else { throw MusicProviderError.unsupported }
        let encodeSongComment: (SongComment) -> [String: Any] = { c in
            [
                "commentId": c.id,
                "content": c.content,
                "time": Int64((c.time?.timeIntervalSince1970 ?? 0) * 1000),
                "likedCount": c.likedCount,
                "liked": c.liked,
                "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL ?? ""],
            ]
        }
        switch provider {
        case .qishui:
            guard let trackID = item.qishui?.trackID else { throw MusicProviderError.missingTrack }
            let page = try await QishuiMusicAPI.shared.comments(trackID: trackID, sort: .hot, offset: offset, limit: limit)
            try MusicProviderContext.shared.check(ticket)
            let list = page.hot.isEmpty ? page.latest : page.hot
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": list.map(encodeSongComment),
                "comments": [],
                "total": page.total,
                "more": page.more && !list.isEmpty,
            ])
        case .bodian:
            guard let musicID = item.bodian?.musicID else { throw MusicProviderError.missingTrack }
            let pageNum = offset / BodianMusicAPI.commentPageSize + 1
            let page = try await BodianMusicAPI.shared.comments(musicID: musicID, sort: .hot, page: pageNum)
            try MusicProviderContext.shared.check(ticket)
            let mapped: [[String: Any]] = page.comments.map { c in
                [
                    "commentId": c.id,
                    "content": c.content,
                    "time": Int64(c.time.timeIntervalSince1970 * 1000),
                    "likedCount": c.likedCount,
                    "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL?.absoluteString ?? ""],
                ]
            }
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": mapped,
                "comments": [],
                "total": page.total,
                "more": page.more && !mapped.isEmpty,
            ])
        case .kugou:
            let pageNum = offset / max(1, limit) + 1
            let commentTargetID = [item.kugouMixSongID, item.kugouAlbumAudioId]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { (Int64($0) ?? 0) > 0 } ?? ""
            let page = try await KugouMusicAPI.shared.comments(mixSongID: commentTargetID, hash: item.kugouHash, page: pageNum, limit: limit)
            try MusicProviderContext.shared.check(ticket)
            let mapped: [[String: Any]] = page.comments.map { c in
                [
                    "commentId": c.id,
                    "content": c.content,
                    "time": Int64(c.time.timeIntervalSince1970 * 1000),
                    "likedCount": c.likedCount,
                    "user": ["userId": 0, "nickname": c.nickname, "avatarUrl": c.avatarURL?.absoluteString ?? ""],
                ]
            }
            let total = max(page.total, mapped.count)
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": mapped,
                "comments": [],
                "total": total,
                "more": offset + mapped.count < total && !mapped.isEmpty,
            ])
        case .spotify, .appleMusic:
            return try PlatformMusicAPI.decode(SongCommentsPage.self, [
                "hotComments": [],
                "comments": [],
                "total": 0,
                "more": false,
            ])
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    // MARK: - Recents, Ranking, Cloud & Download

    func recentSongs(limit: Int = 100) async throws -> [RecentPlay] {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        switch provider {
        case .kugou:
            let entries = try await KugouMusicAPI.shared.recentSongPlays(limit: limit)
            try MusicProviderContext.shared.check(ticket)
            return entries.map { RecentPlay(song: register($0.song), playedAt: $0.playedAt) }
        case .qishui:
            let entries = try await QishuiMusicAPI.shared.recentSongPlays(limit: limit)
            try MusicProviderContext.shared.check(ticket)
            return entries.map { RecentPlay(song: register($0.song), playedAt: $0.playedAt) }
        case .bodian:
            let songs = try await BodianMusicAPI.shared.recentPlays(limit: limit)
            try MusicProviderContext.shared.check(ticket)
            let now = Date()
            return songs.enumerated().map { RecentPlay(song: register($0.element), playedAt: now.addingTimeInterval(-Double($0.offset))) }
        case .spotify:
            return []
        case .appleMusic:
            let songs = try await AppleMusicAPI.shared.getDailySongs()
            try MusicProviderContext.shared.check(ticket)
            let now = Date()
            return songs.enumerated().map { RecentPlay(song: register($0.element), playedAt: now.addingTimeInterval(-Double($0.offset))) }
        case .netease, .qq:
            throw MusicProviderError.unsupported
        }
    }

    func hotSearchWords(for platform: MusicPlatform, limit: Int = 20) async throws -> [String] {
        switch platform {
        case .kugou:
            return try await KugouMusicAPI.shared.hotWords(limit: limit)
        case .qishui:
            return try await QishuiMusicAPI.shared.hotSearchWords(limit: limit)
        case .bodian:
            return Array(try await BodianMusicAPI.shared.hotSearchWords().prefix(max(limit, 1)))
        case .spotify, .appleMusic, .netease, .qq:
            return []
        }
    }

    func playRecords(week: Bool) async throws -> [PlayRecordItem] {
        guard let provider = activePlatform else { return [] }
        let scope = await MainActor.run { AccountStore.shared.offlineScope }
        let local = await MainActor.run {
            LocalPlayStatsStore.shared.playRecordItems(accountScope: scope, week: week)
        }
        if provider == .kugou {
            let ticket = MusicProviderContext.shared.ticket
            if let entries = try? await KugouMusicAPI.shared.listeningRanking(week: week) {
                try MusicProviderContext.shared.check(ticket)
                let remote: [PlayRecordItem] = entries.compactMap { entry in
                    let track = register(entry.song)
                    return PlayRecordItem(playCount: entry.count, score: entry.count, song: track)
                }
                if !remote.isEmpty { return remote }
            }
        }
        return local
    }

    func cloudSongs() async throws -> MusicAPI.CloudResponse {
        guard activePlatform == .kugou else {
            return try PlatformMusicAPI.decode(MusicAPI.CloudResponse.self, ["data": [], "hasMore": false])
        }
        let ticket = MusicProviderContext.shared.ticket
        let library = try await KugouMusicAPI.shared.cloudLibrary()
        try MusicProviderContext.shared.check(ticket)
        let rows: [[String: Any]] = library.songs.compactMap { song in
            let track = register(song)
            guard let data = try? JSONEncoder().encode(track),
                  let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return [
                "songId": track.id,
                "songName": track.name,
                "artist": track.artistNames,
                "album": track.album.name,
                "fileSize": Int(song.kugouCloud?.byteCount ?? 0),
                "simpleSong": obj,
            ]
        }
        var payload: [String: Any] = ["data": rows, "hasMore": false]
        if let used = library.usedBytes { payload["size"] = used }
        if let maxBytes = library.maxBytes { payload["maxSize"] = maxBytes }
        return try PlatformMusicAPI.decode(MusicAPI.CloudResponse.self, payload)
    }

    /// 把各平台自己的错误收敛成下载错误：试听片段 → `.previewOnly`，其余原样上抛。
    static func offlineFailure(from error: Error) -> Error {
        if let qishui = error as? QishuiError, case .previewOnly = qishui { return OfflineAudioError.previewOnly }
        if let bodian = error as? BodianError, case .previewOnly = bodian { return OfflineAudioError.previewOnly }
        return error
    }

    func downloadResource(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        restore(track)
        if track.platformSong?.kugouCloud != nil {
            throw OfflineAudioError.cloudUnsupported
        }
        let provider = track.platformSong?.source ?? activePlatform?.source ?? .netease
        // 平台侧的「只给试听」要翻译成下载列表里能读懂的失败原因。
        var response: SongURLData?
        var lastError: Error = OfflineAudioError.unavailable
        for candidate in MusicAPI.downloadFallbackLevels(from: level) {
            try Task.checkCancellation()
            do {
                if let result = try await songURLs(ids: [track.id], level: candidate, forDownload: true).first,
                   result.url != nil, result.freeTrialInfo == nil {
                    response = result
                    break
                }
            } catch is CancellationError { throw CancellationError() }
            catch { lastError = Self.offlineFailure(from: error) }
        }
        if response == nil { throw lastError }
        guard provider.isExtraPlatform,
              let resolved = response,
              let rawURL = resolved.url,
              let url = URL(string: rawURL) else {
            throw OfflineAudioError.unavailable
        }
        let ext = (resolved.type ?? url.pathExtension).lowercased()
        let format = OfflineAudioFormat(rawValue: ext) ?? (ext == "flac" ? .flac : (ext == "m4a" || ext == "aac" ? .m4a : .mp3))
        let md5 = (resolved.md5?.isEmpty == false ? resolved.md5! : Data("\(provider.rawValue):\(track.id):\(level)".utf8).md5Hex()).lowercased()
        let duration = track.duration > 0 ? track.duration : Double(max(1, resolved.time)) / 1000
        let identity = OfflineAudioIdentity(
            accountScope: accountScope,
            trackID: track.id,
            source: Upstream.tag,
            quality: resolved.level ?? resolved.servedQualityLevel(forRequested: level),
            format: format,
            contentMD5: md5
        )
        let byteCount: Int64
        if url.isFileURL {
            byteCount = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        } else if resolved.size > 0 {
            byteCount = Int64(resolved.size)
        } else {
            var request = URLRequest(url: url, timeoutInterval: 6)
            request.httpMethod = "HEAD"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode == 200, http.expectedContentLength > 0 {
                byteCount = http.expectedContentLength
            } else { byteCount = 1 }
        }
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: byteCount, duration: duration,
                                                checksumMD5: resolved.md5?.isEmpty == false ? resolved.md5 : nil)
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    // MARK: - Playlist & Collection Mutations

    func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        guard let provider = activePlatform else { throw MusicProviderError.unsupported }
        switch provider {
        case .kugou:
            let created = try await KugouMusicAPI.shared.createPlaylist(name: name, isPrivate: isPrivate)
            return try registerPlaylist(created, owned: true).id
        case .qishui:
            let created = try await QishuiMusicAPI.shared.createPlaylist(name: name, isPrivate: isPrivate)
            return try registerPlaylist(created, owned: true).id
        case .bodian:
            let created = try await BodianMusicAPI.shared.createPlaylist(name: name, isPrivate: isPrivate)
            return try registerPlaylist(created, owned: true).id
        case .spotify:
            let created = try await SpotifyMusicAPI.shared.createPlaylist(name: name)
            return try registerPlaylist(created, owned: true).id
        case .appleMusic:
            let created = try await AppleMusicAPI.shared.createPlaylist(name: name)
            return try registerPlaylist(created, owned: true).id
        default:
            throw MusicProviderError.unsupported
        }
    }

    func deletePlaylist(id: Int) async throws {
        ensureLoaded()
        guard let provider = activePlatform, let item = catalog.playlists[id] else { throw MusicProviderError.unsupported }
        switch provider {
        case .kugou:
            try await KugouMusicAPI.shared.unsubscribePlaylist(listID: item.id)
        case .qishui:
            guard let pid = item.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            try await QishuiMusicAPI.shared.deletePlaylist(id: pid)
        case .bodian:
            guard let pid = item.bodian?.playlistID else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.deletePlaylist(pid)
        default:
            throw MusicProviderError.unsupported
        }
    }

    func renamePlaylist(id: Int, name: String) async throws -> String {
        ensureLoaded()
        guard let provider = activePlatform, var item = catalog.playlists[id] else { throw MusicProviderError.unsupported }
        let updated: String
        switch provider {
        case .kugou:
            updated = try await KugouMusicAPI.shared.renamePlaylist(item, name: name)
        case .qishui:
            guard let pid = item.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            updated = try await QishuiMusicAPI.shared.renamePlaylist(id: pid, name: name)
        case .bodian:
            guard let pid = item.bodian?.playlistID else { throw MusicProviderError.missingTrack }
            updated = try await BodianMusicAPI.shared.renamePlaylist(pid, name: name)
        default:
            throw MusicProviderError.unsupported
        }
        item.name = updated
        catalog.playlists[id] = item
        return updated
    }

    func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        ensureLoaded()
        guard let provider = activePlatform, let playlist = catalog.playlists[playlistID] else {
            throw MusicProviderError.unsupported
        }
        let adding = (op == "add")
        let songs: [ProviderSong] = try trackIDs.map { try song($0) }
        guard !songs.isEmpty else { throw MusicProviderError.missingTrack }
        switch provider {
        case .kugou:
            if adding {
                try await KugouMusicAPI.shared.addSongs(listID: playlist.id, songs: songs)
            } else {
                try await KugouMusicAPI.shared.deleteSongs(listID: playlist.id, songs: songs)
            }
        case .qishui:
            guard let pid = playlist.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.qishui?.trackID }.filter { !$0.isEmpty }
            guard !tids.isEmpty else { throw MusicProviderError.missingTrack }
            if adding {
                try await QishuiMusicAPI.shared.appendPlaylistTracks(playlistID: pid, trackIDs: tids)
            } else {
                try await QishuiMusicAPI.shared.deletePlaylistTracks(playlistID: pid, trackIDs: tids)
            }
        case .bodian:
            guard let pid = playlist.bodian?.playlistID else { throw MusicProviderError.missingTrack }
            let mids = songs.compactMap { $0.bodian?.musicID }.filter { !$0.isEmpty }
            guard !mids.isEmpty else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.editPlaylist(pid, musicIDs: mids, adding: adding)
        case .spotify:
            guard let ref = playlist.spotify else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.spotify?.trackID }.filter { !$0.isEmpty }
            guard !tids.isEmpty else { throw MusicProviderError.missingTrack }
            try await SpotifyMusicAPI.shared.updatePlaylistTracks(playlistID: ref.playlistID, isLiked: ref.isLiked, trackIDs: tids, adding: adding)
        case .appleMusic:
            guard let ref = playlist.appleMusic, adding else { throw MusicProviderError.unsupported }
            let cids = songs.compactMap { $0.appleMusic?.catalogID.isEmpty == false ? $0.appleMusic?.catalogID : $0.appleMusic?.rawID }.filter { !$0.isEmpty }
            guard !cids.isEmpty else { throw MusicProviderError.missingTrack }
            try await AppleMusicAPI.shared.addTracksToPlaylist(playlistID: ref.playlistID, catalogIDs: cids)
        default:
            throw MusicProviderError.unsupported
        }
    }

    func addTracksForOtherAccount(platform: MusicPlatform,
                                  playlistID: Int,
                                  tracks: [Track],
                                  credentials: [String: String]) async throws {
        ensureLoaded()
        guard let playlist = catalog.playlists[playlistID] else {
            throw MusicProviderError.unsupported
        }
        let songs: [ProviderSong] = try tracks.map { track in
            if let ps = track.platformSong { return ps }
            return try song(track.id)
        }
        guard !songs.isEmpty else { throw MusicProviderError.missingTrack }
        switch platform {
        case .kugou:
            let api = KugouMusicAPI(playlistCredentials: credentials)
            try await api.addSongs(listID: playlist.id, songs: songs)
        case .qishui:
            guard let pid = playlist.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.qishui?.trackID }.filter { !$0.isEmpty }
            guard !tids.isEmpty else { throw MusicProviderError.missingTrack }
            try await QishuiMusicAPI.shared.appendPlaylistTracks(playlistID: pid, trackIDs: tids, credentials: credentials)
        case .bodian:
            guard let pid = playlist.bodian?.playlistID else { throw MusicProviderError.missingTrack }
            let mids = songs.compactMap { $0.bodian?.musicID }.filter { !$0.isEmpty }
            guard !mids.isEmpty else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.updatePlaylist(pid, musicIDs: mids, remove: false, credentials: credentials)
        case .spotify:
            guard let ref = playlist.spotify else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.spotify?.trackID }.filter { !$0.isEmpty }
            guard !tids.isEmpty else { throw MusicProviderError.missingTrack }
            try await SpotifyMusicAPI.shared.updatePlaylistTracks(playlistID: ref.playlistID, isLiked: ref.isLiked, trackIDs: tids, adding: true)
        case .appleMusic:
            guard let ref = playlist.appleMusic else { throw MusicProviderError.missingTrack }
            let cids = songs.compactMap { $0.appleMusic?.catalogID.isEmpty == false ? $0.appleMusic?.catalogID : $0.appleMusic?.rawID }.filter { !$0.isEmpty }
            guard !cids.isEmpty else { throw MusicProviderError.missingTrack }
            try await AppleMusicAPI.shared.addTracksToPlaylist(playlistID: ref.playlistID, catalogIDs: cids, credentials: credentials)
        default:
            throw MusicProviderError.unsupported
        }
    }

    /// Removes tracks from a saved account's playlist without switching the
    /// active platform. Every provider receives that account's own credentials.
    func removeTracksForOtherAccount(platform: MusicPlatform,
                                     playlistID: Int,
                                     tracks: [Track],
                                     credentials: [String: String]) async throws {
        ensureLoaded()
        guard let playlist = catalog.playlists[playlistID], playlist.source.platform == platform else {
            throw MusicProviderError.unsupported
        }
        let songs: [ProviderSong] = try tracks.map { track in
            if let ps = track.platformSong { return ps }
            return try song(track.id)
        }
        guard !songs.isEmpty, songs.allSatisfy({ $0.source.platform == platform }) else { throw MusicProviderError.missingTrack }
        switch platform {
        case .kugou:
            let api = KugouMusicAPI(playlistCredentials: credentials)
            try await api.deleteSongs(listID: playlist.id, songs: songs)
        case .qishui:
            guard let pid = playlist.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.qishui?.trackID }.filter { !$0.isEmpty }
            guard tids.count == songs.count else { throw MusicProviderError.missingTrack }
            try await QishuiMusicAPI.shared.deletePlaylistTracks(
                playlistID: pid, trackIDs: tids, credentials: credentials
            )
        case .bodian:
            guard let pid = playlist.bodian?.playlistID else { throw MusicProviderError.missingTrack }
            let mids = songs.compactMap { $0.bodian?.musicID }.filter { !$0.isEmpty }
            guard mids.count == songs.count else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.updatePlaylist(pid, musicIDs: mids, remove: true, credentials: credentials)
        case .spotify:
            guard let ref = playlist.spotify else { throw MusicProviderError.missingTrack }
            let tids = songs.compactMap { $0.spotify?.trackID }.filter { !$0.isEmpty }
            guard tids.count == songs.count else { throw MusicProviderError.missingTrack }
            try await SpotifyMusicAPI.shared.updatePlaylistTracks(playlistID: ref.playlistID, isLiked: ref.isLiked, trackIDs: tids, adding: false)
        default:
            throw MusicProviderError.unsupported
        }
    }

    struct KugouHomeData {
        var playlists: [PlaylistSummary] = []
        var trending: [Track] = []
        var forYou: [Track] = []
        var newSongs: [Track] = []
        var hiddenGems: [Track] = []
        var toplists: [ToplistItem] = []
        var newAlbums: [AlbumSummary] = []
        var topArtists: [ArtistSummary] = []
    }

    func kugouHomeDiscovery() async throws -> KugouHomeData {
        guard activePlatform == .kugou else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let api = KugouMusicAPI.shared
        async let playlistsTask = try? recommendedPlaylists(limit: 30)
        async let hotTask = try? api.cardSongs(.hot)
        async let forYouTask = try? api.cardSongs(.forYou)
        async let newSongsTask = try? api.newSongs()
        async let gemsTask = try? api.cardSongs(.hiddenGems)
        async let chartsTask = try? toplists()
        async let albumsTask = try? newAlbums(limit: 20)
        async let artistsTask = try? topArtists(limit: 30)

        let (lists, hot, fy, fresh, gems, charts, albums, artists) =
            await (playlistsTask, hotTask, forYouTask, newSongsTask, gemsTask, chartsTask, albumsTask, artistsTask)
        try MusicProviderContext.shared.check(ticket)

        var out = KugouHomeData()
        out.playlists = lists ?? []
        if let hot, !hot.isEmpty { out.trending = tracks(hot) }
        if let fy, !fy.isEmpty { out.forYou = tracks(fy) }
        if let fresh, !fresh.isEmpty { out.newSongs = tracks(fresh) }
        if let gems, !gems.isEmpty { out.hiddenGems = tracks(gems) }
        out.toplists = charts ?? []
        out.newAlbums = albums ?? []
        out.topArtists = Array((artists ?? []).shuffled().prefix(12))
        return out
    }

    struct BodianHomeData {
        var encounterSongs: [Track] = []
        var similarSongs: [Track] = []
        var personalPlaylists: [PlaylistSummary] = []
        var treasurePlaylists: [PlaylistSummary] = []
        var themePlaylists: [PlaylistSummary] = []
        var toplists: [ToplistItem] = []
    }

    func bodianHomeDiscovery() async throws -> BodianHomeData {
        guard activePlatform == .bodian else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        async let sectionsTask = try? BodianMusicAPI.shared.homeSections()
        async let chartsTask = try? toplists()
        let (sectionsOpt, chartsOpt) = await (sectionsTask, chartsTask)
        try MusicProviderContext.shared.check(ticket)

        var out = BodianHomeData()
        out.toplists = chartsOpt ?? []
        for section in sectionsOpt ?? [] {
            switch (section.type, section.content) {
            case (3, .songs(let songs)) where out.encounterSongs.isEmpty:
                out.encounterSongs = tracks(songs)
            case (10, .songs(let songs)) where out.similarSongs.isEmpty:
                out.similarSongs = tracks(songs)
            case (4, .playlists(let lists)) where out.personalPlaylists.isEmpty:
                var seen = Set<Int>()
                out.personalPlaylists = (try? lists.map { try registerPlaylist($0) }.filter { seen.insert($0.id).inserted }) ?? []
            case (5, .playlists(let lists)) where out.treasurePlaylists.isEmpty:
                var seen = Set<Int>()
                out.treasurePlaylists = (try? lists.map { try registerPlaylist($0) }.filter { seen.insert($0.id).inserted }) ?? []
            case (11, .playlists(let lists)) where out.themePlaylists.isEmpty:
                var seen = Set<Int>()
                out.themePlaylists = (try? lists.map { try registerPlaylist($0) }.filter { seen.insert($0.id).inserted }) ?? []
            default:
                break
            }
        }
        return out
    }

    func kugouExplorePlaylists(sort: KugouMusicAPI.PlaylistSort) async throws -> [PlaylistSummary] {
        try await ProviderPlatformOverride.runHome(as: .kugou) {
            let ticket = MusicProviderContext.shared.ticket
            let lists = try await KugouMusicAPI.shared.sortedPlaylists(sort)
            try MusicProviderContext.shared.check(ticket)
            return try lists.map { try registerPlaylist($0) }
        }
    }

    func bodianExplorePlaylists(category: String, limit: Int = 50, offset: Int = 0) async throws
        -> (playlists: [PlaylistSummary], hasMore: Bool) {
        try await ProviderPlatformOverride.runHome(as: .bodian) {
            let ticket = MusicProviderContext.shared.ticket
            if let catID = BodianMusicAPI.playlistCategories.first(where: { $0.name == category })?.id {
                let page = try await BodianMusicAPI.shared.categoryPlaylists(catID, limit: limit, offset: offset)
                try MusicProviderContext.shared.check(ticket)
                return (try page.playlists.map { try registerPlaylist($0) }, page.hasMore)
            }
            if offset > 0 { return ([], false) }
            let lists = try await BodianMusicAPI.shared.homePlaylists()
            try MusicProviderContext.shared.check(ticket)
            return (try lists.map { try registerPlaylist($0) }, false)
        }
    }

    func qishuiListeningScenes() async throws -> [QishuiListeningScene] {
        guard activePlatform == .qishui else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let scenes = try await QishuiMusicAPI.shared.listeningScenes()
        try MusicProviderContext.shared.check(ticket)
        return scenes
    }

    func qishuiSceneTracks(_ scene: QishuiListeningScene) async throws -> [Track] {
        // 推荐页的多平台板块会以激活账号（可能是网易云/QQ/酷狗）的身份去点汽水磁贴，
        // 这里不能要求 activePlatform == .qishui，否则跨平台点击直接 unsupported。
        // 用 ProviderPlatformOverride 借用汽水身份取流，取完再交回播放器。
        try await ProviderPlatformOverride.run(as: .qishui) {
            let ticket = MusicProviderContext.shared.ticket
            let state = QishuiMusicAPI.shared.feedState(.scene(scene))
            let page = try await QishuiMusicAPI.shared.feedPage(state)
            try MusicProviderContext.shared.check(ticket)
            return tracks(page.songs)
        }
    }

    func qishuiDiscoveryRadios() async throws -> [PlaylistSummary] {
        guard activePlatform == .qishui else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let radios = try await QishuiMusicAPI.shared.discoveryRadios()
        try MusicProviderContext.shared.check(ticket)
        return try radios.map { try registerPlaylist($0) }
    }

    func qishuiDiscoveryPlaylists(excluding exposureIDs: [UInt64]) async throws
        -> (playlists: [PlaylistSummary], exposureIDs: [UInt64], hasMore: Bool) {
        try await ProviderPlatformOverride.runHome(as: .qishui) {
            let ticket = MusicProviderContext.shared.ticket
            let page = try await QishuiMusicAPI.shared.discoveryPlaylists(excluding: exposureIDs)
            try MusicProviderContext.shared.check(ticket)
            let summaries = try page.items.map { try registerPlaylist($0) }
            return (summaries, page.exposureIDs, page.hasMore)
        }
    }

    func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        ensureLoaded()
        guard let provider = activePlatform, let item = catalog.playlists[id] else { throw MusicProviderError.unsupported }
        switch provider {
        case .qishui:
            guard let pid = item.qishui?.playlistID else { throw MusicProviderError.missingTrack }
            try await QishuiMusicAPI.shared.setCollection(.playlist, id: pid, saved: subscribe)
        case .bodian:
            guard let ref = item.bodian else { throw MusicProviderError.missingTrack }
            try await BodianMusicAPI.shared.setCollected(.playlist, id: ref.playlistID, source: ref.source, saved: subscribe)
        case .spotify:
            guard let pid = item.spotify?.playlistID else { throw MusicProviderError.missingTrack }
            try await SpotifyMusicAPI.shared.subscribePlaylist(playlistID: pid, subscribed: subscribe)
        case .appleMusic:
            let cid = item.appleMusic?.catalogID.isEmpty == false ? item.appleMusic!.catalogID : (item.appleMusic?.playlistID ?? "")
            guard !cid.isEmpty else { throw MusicProviderError.missingTrack }
            try await AppleMusicAPI.shared.subscribePlaylist(catalogID: cid, subscribe: subscribe)
        default:
            throw MusicProviderError.unsupported
        }
    }

    func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        ensureLoaded()
        guard let provider = activePlatform, let item = catalog.albums[id] else { throw MusicProviderError.unsupported }
        switch provider {
        case .qishui:
            try await QishuiMusicAPI.shared.setCollection(.album, id: item.id, saved: subscribe)
        case .bodian:
            try await BodianMusicAPI.shared.setCollected(.album, id: item.id, saved: subscribe)
        case .spotify:
            try await SpotifyMusicAPI.shared.subscribeAlbum(albumID: item.id, saved: subscribe)
        case .appleMusic:
            try await AppleMusicAPI.shared.subscribeAlbum(catalogID: item.id, subscribe: subscribe)
        default:
            throw MusicProviderError.unsupported
        }
    }

    func subscribeArtist(id: Int, subscribe: Bool) async throws {
        ensureLoaded()
        guard let provider = activePlatform, let item = catalog.artists[id] else { throw MusicProviderError.unsupported }
        switch provider {
        case .kugou:
            guard let singerID = Int(item.id), singerID > 0 else { throw MusicProviderError.missingTrack }
            try await KugouMusicAPI.shared.setFollowed(singerID: singerID, follow: subscribe)
        case .qishui:
            try await QishuiMusicAPI.shared.setCollection(.artist, id: item.id, saved: subscribe)
        case .bodian:
            try await BodianMusicAPI.shared.setCollected(.artist, id: item.id, saved: subscribe)
        default:
            throw MusicProviderError.unsupported
        }
    }

    struct SpotifyHomeShelf: Identifiable {
        let id: String
        let title: String
        let playlists: [PlaylistSummary]
    }

    struct SpotifyHomeData {
        var madeSections: [SpotifyHomeShelf] = []
        var homeSections: [SpotifyHomeShelf] = []
        var madeForYou: [PlaylistSummary] = []
        var playlists: [PlaylistSummary] = []
        var similarSongs: [Track] = []
        var newAlbums: [AlbumSummary] = []
    }

    func spotifyHomeDiscovery(refresh: Bool = false) async throws -> SpotifyHomeData {
        guard activePlatform == .spotify else { throw MusicProviderError.unsupported }
        if let creds = ProviderPlatformOverride.homeCredentials(for: .spotify), !creds.isEmpty {
            try? SpotifyMusicAPI.shared.restore(creds)
        }
        let ticket = MusicProviderContext.shared.ticket
        async let feedTask = try SpotifyMusicAPI.shared.getHomeFeed(refresh: refresh)
        async let albumsTask = try? SpotifyMusicAPI.shared.getNewAlbums(limit: 20, offset: 0)
        let feed = try await feedTask
        let whatsNew = (await albumsTask) ?? []
        try MusicProviderContext.shared.check(ticket)

        var seenAlbumIDs = Set<String>()
        var mergedAlbums: [ProviderAlbum] = []
        for al in whatsNew + feed.homeAlbums {
            if seenAlbumIDs.insert(al.id).inserted { mergedAlbums.append(al) }
        }
        let madeShelves: [SpotifyHomeShelf] = try feed.madeSections.enumerated().compactMap { idx, sec in
            let mapped = try sec.playlists.map { try registerPlaylist($0) }
            guard !mapped.isEmpty else { return nil }
            let cleanTitle = sec.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpotifyHomeShelf(
                id: sec.uri.isEmpty ? "made-\(idx)" : sec.uri,
                title: cleanTitle.isEmpty ? L("为你打造") : cleanTitle,
                playlists: mapped
            )
        }
        let homeShelves: [SpotifyHomeShelf] = try feed.homeSections.enumerated().compactMap { idx, sec in
            let mapped = try sec.playlists.map { try registerPlaylist($0) }
            guard !mapped.isEmpty else { return nil }
            let cleanTitle = sec.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return SpotifyHomeShelf(
                id: sec.uri.isEmpty ? "home-\(idx)" : sec.uri,
                title: cleanTitle.isEmpty ? L("精选歌单") : cleanTitle,
                playlists: mapped
            )
        }
        return SpotifyHomeData(
            madeSections: madeShelves,
            homeSections: homeShelves,
            madeForYou: try feed.madeForYou.map { try registerPlaylist($0) },
            playlists: try feed.playlists.map { try registerPlaylist($0) },
            similarSongs: tracks(feed.similarSongs),
            newAlbums: try mergedAlbums.map(registerAlbum)
        )
    }

    struct AppleMusicHomeShelf: Identifiable {
        let id: String
        let title: String
        let playlists: [PlaylistSummary]
    }

    struct AppleMusicHomeData {
        var sections: [AppleMusicHomeShelf] = []
        var playlistSections: [AppleMusicHomeShelf] = []
        var playlists: [PlaylistSummary] = []
        var songs: [Track] = []
        var albums: [AlbumSummary] = []
    }

    func appleMusicHomeDiscovery(refresh: Bool = false) async throws -> AppleMusicHomeData {
        guard activePlatform == .appleMusic else { throw MusicProviderError.unsupported }
        let creds = ProviderPlatformOverride.homeCredentials(for: .appleMusic)
        let ticket = MusicProviderContext.shared.ticket
        let bundle = try await AppleMusicAPI.shared.getHomeDiscovery(credentials: creds)
        try MusicProviderContext.shared.check(ticket)
        let shelves: [AppleMusicHomeShelf] = try bundle.sections.compactMap { sec in
            let mapped = try sec.playlists.map { try registerPlaylist($0) }
            guard !mapped.isEmpty else { return nil }
            return AppleMusicHomeShelf(id: sec.id, title: sec.title, playlists: mapped)
        }
        let plShelves: [AppleMusicHomeShelf] = try bundle.playlistSections.compactMap { sec in
            let mapped = try sec.playlists.map { try registerPlaylist($0) }
            guard !mapped.isEmpty else { return nil }
            return AppleMusicHomeShelf(id: sec.id, title: sec.title, playlists: mapped)
        }
        return AppleMusicHomeData(
            sections: shelves,
            playlistSections: plShelves,
            playlists: try bundle.playlists.map { try registerPlaylist($0) },
            songs: tracks(bundle.songs),
            albums: try bundle.albums.map(registerAlbum)
        )
    }
}
