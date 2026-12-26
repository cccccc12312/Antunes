import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct QQPlaylistDetailView: View {
    let playlist: QQMusicAuth.PlaylistSummary
    /// 非 nil 时表示这是「其他已登录账号」的歌单：曲目用这份凭证读取，
    /// 不读写当前账号的缓存，也不提供改名/收藏等写操作。
    var credentialsOverride: [String: String]?
    var accountUinOverride: String?
    var canRemoveSavedTracks = false
    var ownerNameOverride: String?
    var publicRead = false
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var downloads = DownloadManager.shared
    #if os(iOS)
    @Environment(\.miniPlayerFrame) private var miniPlayerFrame
    @Environment(\.floatingChromeClearance) private var floatingChromeClearance
    #endif

    @State private var tracks: [Track] = []
    @State private var playCount = 0
    @State private var descriptionText = ""
    @State private var coverURLOverride: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showEditSheet = false
    @State private var editDesc = ""
    @State private var selectedCoverPhoto: PhotosPickerItem?
    @State private var pendingCoverData: Data?
    @State private var isSaving = false
    @State private var editError = ""
    @State private var showDeleteConfirm = false
    @State private var isSubscribed = false
    @State private var filterText = ""
    @State private var showSearch = false
    @State private var searchFocused = false
    #if os(iOS)
    @State private var containerSize: CGSize = UIScreen.main.bounds.size
    #else
    @State private var containerSize: CGSize = .zero
    #endif
    @State private var isSelecting = false
    @State private var selectedIDs: Set<Int> = []
    @State private var manualOrder: [Int] = []
    @State private var reorderSyncTask: Task<Void, Never>?
    @State private var preReorderTracks: [Track]?
    @State private var addSelectionToPlaylist = false
    @State private var locateTrackID: Int?
    @State private var locateRequest = 0

    #if os(iOS)
    var coverPreference = CollectionCoverPreference()
    /// 竖屏经典封面的操作按钮偏好与网易云歌单共用：只保存被关掉的按钮，默认全部显示。
    @AppStorage("playlistActionHidden") private var hiddenPlaylistActionIDs = ""
    @State private var showPlaylistActionSettings = false
    #endif
    @EnvironmentObject private var player: PlayerService

    private var cacheKey: String {
        playlist.isToplist ? "top-\(playlist.id)" : playlist.id
    }

    private var effectiveDirID: Int {
        if playlist.dirid > 0 { return playlist.dirid }
        if qqAuth.likedPlaylist?.id == playlist.id { return 201 }
        return qqAuth.createdPlaylists.first(where: { $0.id == playlist.id })?.dirid ?? 0
    }

    private var queueOrigin: QueuePlaylistOrigin {
        QueuePlaylistOrigin(platform: MusicPlatform.qq.displayName, name: isLikedPlaylist ? "我喜欢的音乐" : playlist.name,
            target: .qq(playlist, publicRead: publicRead, accountID: accountUinOverride, ownerName: ownerNameOverride))
    }

    private var isLikedPlaylist: Bool {
        effectiveDirID == 201 || qqAuth.likedPlaylist?.id == playlist.id
    }

    /// 其他账号不能通过当前账号的接口编辑。
    private var isOtherAccountPlaylist: Bool { credentialsOverride != nil || (publicRead && !qqAuth.isLoggedIn) }

    private var isOwnPlaylist: Bool {
        !isOtherAccountPlaylist && effectiveDirID > 0
    }

    /// 只有非本人、非榜单的普通歌单才有「收藏歌单」按钮。
    private var showsCollectionFavorite: Bool {
        !isLikedPlaylist && !isOwnPlaylist && !isOtherAccountPlaylist && !playlist.isToplist
    }

    #if os(iOS)
    private func isPlaylistActionVisible(_ key: String) -> Bool {
        !PlaylistActionVisibility.hidden(in: hiddenPlaylistActionIDs).contains(key)
    }

    /// “播放全部”是主操作始终保留；这里只列出这张歌单实际拥有的次要操作。
    private var playlistActionOptions: [PlaylistActionOption] {
        var options: [PlaylistActionOption] = []
        if showsCollectionFavorite {
            options.append(.init(id: "subscribe", title: "收藏歌单", systemImage: "star",
                                 detail: "收藏或取消收藏这张歌单"))
        }
        options.append(.init(id: "shuffle", title: "随机播放", systemImage: "shuffle",
                             detail: "打乱顺序播放当前歌单"))
        options.append(.init(id: "select", title: "选择歌曲", systemImage: "checkmark.circle",
                             detail: "批量下载、收藏或添加到歌单"))
        options.append(.init(id: "download", title: "下载全部", systemImage: "arrow.down.circle",
                             detail: "下载歌单内全部歌曲"))
        options.append(.init(id: "locate", title: "定位当前歌曲", systemImage: "scope",
                             detail: "定位到正在播放的歌曲"))
        return options
    }
    #endif

    private var creatorDisplayName: String {
        if let ownerNameOverride, !ownerNameOverride.isEmpty { return ownerNameOverride }
        return isOwnPlaylist ? (qqAuth.nickname.isEmpty ? "QQ 音乐" : qqAuth.nickname) : "QQ 音乐"
    }

    private var countAndPlayText: String {
        let count = tracks.isEmpty ? playlist.trackCount : tracks.count
        return "\(count) 首" + (playCount > 0 ? " · \(Formatters.playCount(playCount)) 次播放" : "")
    }

    private var effectiveCoverURL: String {
        if let coverURLOverride, !coverURLOverride.isEmpty { return coverURLOverride }
        if isLikedPlaylist {
            return qqAuth.resolvePlaylistCoverURL(playlistID: playlist.id, remoteURL: "", isLiked: true)
        }
        if let c = qqAuth.createdPlaylists.first(where: { $0.id == playlist.id })?.coverURL, !c.isEmpty { return c }
        return qqAuth.resolvePlaylistCoverURL(playlistID: playlist.id, remoteURL: playlist.coverURL)
    }

    @MainActor
    init(playlist: QQMusicAuth.PlaylistSummary,
         credentialsOverride: [String: String]? = nil,
         accountUinOverride: String? = nil,
         ownerNameOverride: String? = nil,
         publicRead: Bool = false) {
        self.playlist = playlist
        self.credentialsOverride = credentialsOverride
        self.accountUinOverride = accountUinOverride
        self.ownerNameOverride = ownerNameOverride
        self.publicRead = publicRead
        let key = playlist.isToplist ? "top-\(playlist.id)" : playlist.id
        let auth = QQMusicAuth.shared
        let liked = credentialsOverride == nil && (playlist.dirid == 201 || auth.likedPlaylist?.id == playlist.id)
        let cached = credentialsOverride == nil ? auth.cachedPlaylistDetail(id: key) : nil
        _tracks = State(initialValue: cached?.tracks ?? [])
        _playCount = State(initialValue: cached?.playCount ?? 0)
        _descriptionText = State(initialValue: liked ? auth.localPlaylistDescription(playlistID: playlist.id) : (cached?.description ?? ""))
        _isSubscribed = State(initialValue: auth.collectedPlaylists.contains { $0.id == playlist.id })
        let orderKey = Self.manualOrderKey(uin: accountUinOverride ?? auth.uin, playlistID: playlist.id)
        UserDefaults.standard.removeObject(forKey: orderKey)
        _manualOrder = State(initialValue: [])
    }

    private static func manualOrderKey(uin: String, playlistID: String) -> String {
        let scope = uin.isEmpty ? "qq:0" : "qq:\(uin)"
        return "playlistOrder.\(scope).\(playlistID)"
    }

    private var orderedTracks: [Track] {
        guard !manualOrder.isEmpty else { return tracks }
        let rank = Dictionary(manualOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let ranked = tracks.filter { rank[$0.id] != nil }.sorted { rank[$0.id, default: 0] < rank[$1.id, default: 0] }
        var iterator = ranked.makeIterator()
        return tracks.map { track in rank[track.id] == nil ? track : iterator.next() ?? track }
    }

    private func moveTrack(_ id: Int, relativeTo target: Int, after: Bool) {
        guard id != target, !isLoading, isOwnPlaylist else { return }
        let current = orderedTracks
        guard let from = current.firstIndex(where: { $0.id == id }) else { return }
        var nextTracks = current
        let moved = nextTracks.remove(at: from)
        guard let index = nextTracks.firstIndex(where: { $0.id == target }) else { return }
        nextTracks.insert(moved, at: index + (after ? 1 : 0))
        let order = nextTracks.map(\.id)
        guard order != current.map(\.id) else { return }
        if preReorderTracks == nil { preReorderTracks = tracks }
        manualOrder = []
        UserDefaults.standard.removeObject(forKey: Self.manualOrderKey(uin: accountUinOverride ?? qqAuth.uin, playlistID: playlist.id))
        tracks = nextTracks
        let dirid = effectiveDirID
        let tid = playlist.id
        reorderSyncTask?.cancel()
        reorderSyncTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            do {
                try await qqAuth.reorderPlaylistTracks(dirid: dirid, tid: tid, songIDs: order)
                await MainActor.run {
                    preReorderTracks = nil
                }
            } catch {
                await MainActor.run {
                    if let rollback = preReorderTracks {
                        tracks = rollback
                        preReorderTracks = nil
                    }
                    ToastCenter.shared.show("歌单排序同步失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private var isLandscape: Bool {
        containerSize.width > containerSize.height && containerSize.width >= 540
    }

    private func leftColumnWidth(_ width: CGFloat) -> CGFloat {
        max(260, min(420, width * 0.42))
    }

    private var filteredTracks: [Track] {
        let base = orderedTracks
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.name.lowercased().contains(q)
                || $0.artistNames.lowercased().contains(q)
                || $0.album.name.lowercased().contains(q)
        }
    }

    private var selectedTrackList: [Track] {
        orderedTracks.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        let wide = HomeView.splitsLandscape(containerSize)
        #if os(iOS)
        let showsGradient = CollectionGradientStyle(rawValue: coverPreference.style(landscape: wide)) != nil
        #else
        let showsGradient = false
        #endif
        ScrollViewReader { proxy in
            content(size: containerSize, wide: wide)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    if newSize != .zero && newSize != containerSize { containerSize = newSize }
                }
                .onChange(of: locateRequest) { _ in
                    guard let id = locateTrackID else { return }
                    DispatchQueue.main.async {
                        withAnimation(AppAnimation.standard) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
        }
        .toolbar {
            #if os(iOS)
            if !wide || !showsGradient {
                if !wide, !showsGradient, !showSearch {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showPlaylistActionSettings = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel("编辑操作按钮")
                        .accessibilityIdentifier("playlist-action-display")
                    }
                }
                GlassToolbarItem {
                    Button {
                        if showsGradient {
                            showSearch.toggle()
                            if !showSearch { filterText = "" }
                        } else {
                            withAnimation(AppAnimation.standard) {
                                showSearch.toggle()
                                if !showSearch { filterText = "" }
                            }
                            searchFocused = showSearch
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("在歌单内查找")
                }
            }
            #endif
        }
        .navigationTitle("")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .playlistEdgeBackOnIOS16()
        .toolbarBackground(showsGradient ? .hidden : .automatic, for: .navigationBar)
        .progressiveTopBarInLandscape()
        #endif
        .sheet(isPresented: $showEditSheet) {
            editSheetContent
        }
        #if os(iOS)
        .sheet(isPresented: $showPlaylistActionSettings) {
            PlaylistActionSettingsSheet(options: playlistActionOptions,
                                        hiddenIDs: $hiddenPlaylistActionIDs)
                .presentationDetents([.height(540), .large])
                .presentationDragIndicator(.visible)
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: PlaylistAddition.notification)) { note in
            guard let change = note.object as? PlaylistAddition, change.platform == .qq,
                  change.accountID == (accountUinOverride ?? qqAuth.uin),
                  change.playlistID == playlist.id else { return }
            var ids = Set(tracks.map(\.id))
            tracks.insert(contentsOf: change.tracks.filter { ids.insert($0.id).inserted }, at: 0)
            Task { await load() }
        }
        .task(id: "\(playlist.id):\(downloads.network.isKnown):\(downloads.network.connected)") {
            if isOtherAccountPlaylist || publicRead {
                // 推荐页按来源账号或游客读取，不读取当前会话的旧快照。
                await load()
                return
            }
            isSubscribed = qqAuth.collectedPlaylists.contains { $0.id == playlist.id }
            if let cached = qqAuth.cachedPlaylistDetail(id: cacheKey) {
                tracks = cached.tracks
                playCount = cached.playCount
                descriptionText = isLikedPlaylist
                    ? qqAuth.localPlaylistDescription(playlistID: playlist.id)
                    : cached.description
                isLoading = false
            } else if isLikedPlaylist {
                descriptionText = qqAuth.localPlaylistDescription(playlistID: playlist.id)
            }
            await load()
        }
    }

    private func openEditor() {
        editDesc = descriptionText
        pendingCoverData = nil
        selectedCoverPhoto = nil
        editError = ""
        showEditSheet = true
    }

    @ViewBuilder
    private func content(size: CGSize, wide: Bool) -> some View {
        let displayed = (isLoading && tracks.isEmpty) || errorMessage != nil ? [] : filteredTracks
        #if os(iOS)
        let styleKey = coverPreference.style(landscape: wide)
        if let gradientStyle = CollectionGradientStyle(rawValue: styleKey) {
            GradientCollectionPage(
                width: size.width,
                landscapeLeftWidth: wide ? leftColumnWidth(size.width) : nil,
                coverURL: URL(string: effectiveCoverURL),
                style: gradientStyle,
                portraitSquareCover: true,
                coverFlowItems: gradientStyle == .coverFlow ? orderedTracks.enumerated().map { index, track in
                    CoverFlowStripItem(id: String(track.id),
                                       coverURL: track.album.picUrl?.resizedImageURL(768),
                                       title: track.name,
                                       subtitle: track.artistNames)
                } : [],
                coverFlowOpen: { index in
                    guard orderedTracks.indices.contains(index) else { return }
                    player.play(tracks: orderedTracks, source: .none, origin: queueOrigin, startAt: orderedTracks[index])
                },
                locateCurrent: {
                    filterText = ""
                    showSearch = false
                    searchFocused = false
                    guard let id = player.currentTrack?.id else { return }
                    locateTrackID = id
                    locateRequest += 1
                },
                canLocateCurrent: player.currentTrack.map { track in
                    orderedTracks.contains { $0.id == track.id }
                } ?? false,
                title: isLikedPlaylist ? "我喜欢的音乐" : playlist.name,
                author: creatorDisplayName,
                description: descriptionText.isEmpty ? nil : descriptionText,
                editDescription: isOwnPlaylist ? { openEditor() } : nil,
                isFavorite: isSubscribed,
                canPlay: !tracks.isEmpty,
                play: { player.play(tracks: orderedTracks, source: .none, origin: queueOrigin) },
                favorite: (!isOwnPlaylist && !playlist.isToplist) ? { toggleFavorite() } : nil,
                shuffle: playShuffled,
                search: {
                    showSearch.toggle()
                    if !showSearch { filterText = "" }
                },
                floatingSearchText: $filterText,
                floatingSearchActive: $showSearch,
                floatingSearchPlaceholder: "搜索歌单内歌曲"
            ) {
                if isSelecting {
                    selectionBar
                        .padding(.top, 8)
                        .padding(.bottom, wide ? 8 : 4)
                } else {
                    HStack(spacing: 10) {
                        Text(countAndPlayText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        selectToggleButton()
                        downloadButton(compact: true)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, wide ? 8 : 4)
                }
            } rows: {
                VStack(alignment: .leading, spacing: 12) {
                    trackListBody(displayed: displayed)
                }
                .id("playlistTop")
            }
            .overlay {
                // 横屏交给 GradientCollectionPage 的导航栏定位键，右下角这颗收起来。
                if !wide {
                    GeometryReader { geo in
                        let clearance = miniPlayerFrame.map { max(0, geo.frame(in: .global).maxY - $0.minY) }
                            ?? floatingChromeClearance ?? Theme.Layout.playerChromeClearance
                        currentTrackLocator
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                            .padding(.trailing, 16)
                            .padding(.bottom, clearance + 24)
                    }
                }
            }
        } else if wide {
            let leftWidth = leftColumnWidth(size.width)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        compactHero
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                        compactActionBar
                            .padding(.horizontal, 16)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Theme.Layout.playerChromeClearance)
                }
                .frame(width: leftWidth)
                .scrollIndicators(.hidden)
                .compatSymmetricTopEdgeEffect()

                Divider().opacity(0.35)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if showSearch {
                            PlaylistSearchField(text: $filterText, isFocused: $searchFocused, placeholder: "搜索歌单内歌曲")
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                        }
                        trackListBody(displayed: displayed)
                            .padding(.top, 8)
                        PlayerClearanceSpacer()
                    }
                }
                .scrollIndicators(.hidden)
                .compatSymmetricTopEdgeEffect()
            }
        } else {
            classicPortrait(displayed: displayed)
        }
        #else
        classicPortrait(displayed: displayed)
        #endif
    }

    @ViewBuilder
    private func trackListBody(displayed: [Track]) -> some View {
        if isLoading && tracks.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if let errorMessage, tracks.isEmpty {
            ErrorStateView(message: errorMessage) { Task { await load() } }
                .frame(minHeight: 200)
        } else if displayed.isEmpty {
            EmptyStateView(icon: "music.note.list", title: filterText.isEmpty ? "暂无歌曲" : "没有匹配的歌曲")
                .frame(minHeight: 200)
        } else {
            #if os(iOS)
            let move: ((Int, Int, Bool) -> Void)? = isSelecting && isOwnPlaylist && !isLoading
                ? { moveTrack($0, relativeTo: $1, after: $2) } : nil
            #else
            let move: ((Int, Int, Bool) -> Void)? = nil
            #endif
            TrackListView(
                tracks: displayed,
                showRank: playlist.isToplist,
                source: .none, origin: queueOrigin,
                removableFromPlaylistID: isOwnPlaylist ? (Int(playlist.id) ?? (playlist.dirid > 0 ? playlist.dirid : nil)) : nil,
                onRemoved: isOwnPlaylist ? { removed in
                    tracks.removeAll { $0.id == removed.id }
                    qqAuth.removeCachedTrack(playlistID: cacheKey, trackID: removed.id)
                } : nil,
                selection: isSelecting ? $selectedIDs : nil,
                onMove: move,
                layout: .stack,
                queue: orderedTracks
            )
            .environment(\.savedRemovals) { track in
                guard canRemoveSavedTracks, let uin = accountUinOverride else { return [] }
                return [SavedRemoval(platform: .qq, accountID: uin, accountName: ownerNameOverride ?? uin,
                                     playlistName: playlist.name, playlistID: playlist.id, dirid: playlist.dirid,
                                     track: track, didRemove: {
                    tracks.removeAll { $0.id == track.id }
                })]
            }
            .padding(.horizontal, 6)
        }
    }

    private func classicPortrait(displayed: [Track]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                compactHero
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
                Section {
                    VStack(alignment: .leading, spacing: 16) {
                        #if os(iOS)
                        if showSearch {
                            PlaylistSearchField(text: $filterText, isFocused: $searchFocused, placeholder: "搜索歌单内歌曲")
                                .padding(.horizontal, 16)
                                .padding(.top, 4)
                        }
                        #endif
                        trackListBody(displayed: displayed)
                    }
                    .padding(.top, 8)
                    PlayerClearanceSpacer()
                } header: {
                    compactActionBar
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .id("playlistTop")
        }
    }

    // MARK: - Compact Hero & Action Bar (1:1 NetEase Parity)

    private var playlistEditorChevron: some View {
        Button { openEditor() } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 9))
                .frame(minWidth: 24, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tertiary)
        .accessibilityLabel("打开歌单编辑")
    }

    private var compactHero: some View {
        let trimmedDesc = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsDescription = isOwnPlaylist && !isOtherAccountPlaylist && trimmedDesc.isEmpty
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                CachedAsyncImage(url: URL(string: effectiveCoverURL), animated: false) {
                    RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                }
                .frame(width: 120, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)

                VStack(alignment: .leading, spacing: 6) {
                    Text(isLikedPlaylist ? "我喜欢的音乐" : playlist.name)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(3)

                    HStack(spacing: 6) {
                        if isOwnPlaylist, !qqAuth.avatarURL.isEmpty {
                            CachedAsyncImage(url: URL(string: qqAuth.avatarURL), animated: false)
                                .frame(width: 18, height: 18)
                                .clipShape(Circle())
                        } else {
                            Image(systemName: "person.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                        }
                        Text(creatorDisplayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if needsDescription {
                            playlistEditorChevron
                        }
                    }

                    Text(countAndPlayText)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if !trimmedDesc.isEmpty {
                Button { openEditor() } label: {
                    HStack(spacing: 4) {
                        Text(trimmedDesc.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开歌单编辑")
            }
        }
    }

    private var compactActionBar: some View {
        Group {
            if isSelecting {
                selectionBar
            } else {
                HStack(spacing: 10) {
                    #if os(iOS)
                    if isPlaylistActionVisible("subscribe") {
                        collectionFavorite
                    }
                    #endif
                    Button {
                        player.play(tracks: orderedTracks, source: .none, origin: queueOrigin)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text("播放全部 (\(tracks.count))")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Theme.accentGradient, in: Capsule())
                        .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                    }
                    .buttonStyle(.pressable)
                    .disabled(tracks.isEmpty)
                    .dualPlaylistMenu { PlayerService.shared.play(tracks: orderedTracks, source: .none, origin: queueOrigin) }

                    #if os(iOS)
                    if isPlaylistActionVisible("shuffle") {
                        CollectionShuffleButton(enabled: !orderedTracks.isEmpty, action: playShuffled)
                            .accessibilityIdentifier("qq-playlist-shuffle")
                    }
                    #else
                    shuffleButton()
                    #endif

                    #if os(iOS)
                    if isPlaylistActionVisible("select") {
                        selectToggleButton()
                    }
                    #else
                    selectToggleButton()
                    #endif

                    #if os(iOS)
                    if isPlaylistActionVisible("download") {
                        downloadButton(compact: true)
                    }
                    #else
                    downloadButton(compact: true)
                    #endif

                    #if os(macOS)
                    collectionFavorite
                    #endif

                    #if os(iOS)
                    if isPlaylistActionVisible("locate") {
                        currentTrackLocator
                    }
                    #else
                    currentTrackLocator
                    #endif
                }
            }
        }
        .animation(AppAnimation.standard, value: isSelecting)
    }

    @ViewBuilder
    private var collectionFavorite: some View {
        if showsCollectionFavorite {
            Button { toggleFavorite() } label: {
                Image(systemName: isSubscribed ? "star.fill" : "star")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isSubscribed ? Color(red: 0.95, green: 0.72, blue: 0.02) : .primary)
                    #if os(iOS)
                    .frame(width: 44, height: 44)
                    .background { collectionRoundGlassSurface() }
                    #else
                    .frame(width: 38, height: 38)
                    .background(.primary.opacity(0.06), in: Circle())
                    #endif
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isSubscribed ? "取消收藏歌单" : "收藏歌单")
        }
    }

    // MARK: - Selection, Download, Locator & Heartbeat

    private func downloadButton(compact: Bool = false) -> some View {
        DownloadCollectionButton(
            tracks: tracks,
            owner: "qq-playlist:\(playlist.id)",
            name: playlist.name,
            enabled: !tracks.isEmpty,
            compact: compact
        )
    }

    @ViewBuilder
    private var currentTrackLocator: some View {
        #if os(iOS)
        PlaylistLocateButton(trackIDs: Set(tracks.map(\.id))) { id in
            filterText = ""
            showSearch = false
            searchFocused = false
            locateTrackID = id
            locateRequest += 1
        }
        #endif
    }

    /// 随机播放整张歌单：从随机一首开始，队列保持随机顺序。
    #if os(iOS)
    private func playShuffled() {
        player.playShuffled(tracks: orderedTracks, source: .none, origin: queueOrigin)
    }
    #else
    private func shuffleButton() -> some View {
        Button {
            guard !orderedTracks.isEmpty else { return }
            if !player.shuffleEnabled { player.toggleShuffle() }
            player.play(tracks: orderedTracks, source: .none, origin: queueOrigin, startAt: orderedTracks.randomElement())
        } label: {
            Image(systemName: "shuffle")
                .font(.system(size: 18, weight: .medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(player.shuffleEnabled ? Theme.accent : Color.primary)
                .frame(width: 38, height: 38)
                .background(.primary.opacity(0.06), in: Circle())
        }
        .buttonStyle(.pressable)
        .disabled(orderedTracks.isEmpty)
        .accessibilityLabel("随机播放")
        .accessibilityIdentifier("qq-playlist-shuffle")
    }
    #endif

    private func selectToggleButton() -> some View {
        Button {
            withAnimation(AppAnimation.standard) {
                isSelecting.toggle()
                if !isSelecting { selectedIDs = [] }
            }
        } label: {
            Image(systemName: isSelecting ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(isSelecting ? Theme.accent : Color.primary)
                .frame(width: 38, height: 38)
                .background(.primary.opacity(0.06), in: Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(isSelecting ? "退出选择" : "选择歌曲")
    }

    private func selectionAction(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .frame(width: 38, height: 38)
                .background(.primary.opacity(0.06), in: Circle())
                .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private var selectionBar: some View {
        HStack(spacing: 10) {
            Text("已选 \(selectedIDs.count) 首")
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 0)
            selectionAction("checkmark.circle", "全选") { toggleSelectAll() }
            selectionAction("arrow.down.circle", "下载所选", enabled: !selectedIDs.isEmpty) { downloadSelection() }
            selectionAction("heart", "收藏所选", enabled: !selectedIDs.isEmpty) { likeSelection() }
            selectionAction("text.badge.plus", "添加到歌单", enabled: !selectedIDs.isEmpty) {
                addSelectionToPlaylist = true
            }
            Button("完成") {
                withAnimation(AppAnimation.standard) {
                    isSelecting = false
                    selectedIDs = []
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.accent)
        }
        .padding(.vertical, 2)
        .addToPlaylistPicker(isPresented: $addSelectionToPlaylist) {
            AddToPlaylistSheet(tracks: selectedTrackList)
        }
    }

    private func toggleSelectAll() {
        let all = Set(tracks.map(\.id))
        if selectedIDs.isSuperset(of: all) { selectedIDs = [] } else { selectedIDs = all }
    }

    private func downloadSelection() {
        let picked = selectedTrackList
        guard !picked.isEmpty else {
            ToastCenter.shared.show("先选几首")
            return
        }
        let owner = "qq-playlist:\(playlist.id)"
        let name = playlist.name
        MeteredDownloadCenter.shared.request(bulk: true, count: picked.count, network: downloads.network) { metered in
            Task {
                await downloads.enqueue(
                    tracks: picked,
                    owner: owner,
                    name: name,
                    quality: SettingsManager.shared.downloadQuality.rawValue,
                    allowsMetered: metered
                )
            }
        }
    }

    private func likeSelection() {
        let picked = selectedTrackList
        guard !picked.isEmpty else {
            ToastCenter.shared.show("先选几首")
            return
        }
        Task {
            do {
                try await qqAuth.modifyPlaylistSongs(dirid: 201, songIDs: picked.map(\.id), add: true)
                ToastCenter.shared.show("已收藏 \(picked.count) 首")
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func toggleFavorite() {
        let next = !isSubscribed
        Task {
            do {
                try await qqAuth.subscribePlaylist(dissid: playlist.id, subscribe: next)
                isSubscribed = next
                ToastCenter.shared.show(next ? "收藏成功" : "已取消收藏")
            } catch {
                ToastCenter.shared.show("操作失败，请重试")
            }
        }
    }

    // MARK: - Edit Sheet

    private var editSheetContent: some View {
        NavigationStack {
            Group {
                if isOwnPlaylist {
                    Form {
                        Section("歌单封面") {
                            HStack(spacing: 12) {
                                Group {
                                    #if canImport(UIKit)
                                    if let pendingCoverData, let image = UIImage(data: pendingCoverData) {
                                        Image(uiImage: image).resizable().scaledToFill()
                                    } else {
                                        CachedAsyncImage(url: URL(string: effectiveCoverURL), animated: false)
                                    }
                                    #else
                                    CachedAsyncImage(url: URL(string: effectiveCoverURL), animated: false)
                                    #endif
                                }
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                PhotosPicker(selection: $selectedCoverPhoto, matching: .images) {
                                    Text("更换封面")
                                        .foregroundStyle(Theme.accent)
                                }
                                .disabled(isSaving)
                            }
                        }
                        Section {
                            TextEditor(text: $editDesc)
                                .frame(minHeight: 112)
                                .accessibilityLabel("歌单简介")
                                .disabled(isSaving)
                        } header: {
                            Text("歌单简介")
                        } footer: {
                            if isLikedPlaylist {
                                Text(QQMusicAuth.likedLocalNotice)
                            }
                        }
                        if isSaving { ProgressView() }
                        if !editError.isEmpty {
                            Text(editError).font(.footnote).foregroundStyle(.red)
                        }
                        if effectiveDirID != 201 {
                            Section {
                                Button("删除歌单", role: .destructive) { showDeleteConfirm = true }
                                    .disabled(isSaving)
                            }
                        }
                    }
                } else {
                    ScrollView {
                        Text(descriptionText.isEmpty ? "暂无简介" : descriptionText)
                            .padding(20)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .navigationTitle(isOwnPlaylist ? "歌单编辑" : "歌单简介")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .confirmationDialog("确认删除歌单？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("确认删除", role: .destructive) { deleteCurrentPlaylist() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这会删除 QQ 音乐上的歌单，无法撤销。")
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("完成") {
                        if isOwnPlaylist { saveEdits() } else { showEditSheet = false }
                    }
                    .disabled(isSaving)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .task(id: selectedCoverPhoto) {
            guard let selectedCoverPhoto else { return }
            isSaving = true
            defer { isSaving = false }
            do {
                guard let data = try await selectedCoverPhoto.loadTransferable(type: Data.self) else {
                    editError = "读取图片失败，请换一张照片"
                    return
                }
                pendingCoverData = data
                editError = ""
            } catch {
                editError = "读取图片失败，请换一张照片"
            }
        }
    }

    private func deleteCurrentPlaylist() {
        guard !isSaving else { return }
        isSaving = true
        editError = ""
        let dirid = effectiveDirID
        Task {
            defer { isSaving = false }
            do {
                try await qqAuth.deletePlaylist(dirid: dirid)
                showEditSheet = false
                ToastCenter.shared.show("歌单已删除")
                dismiss()
            } catch {
                editError = error.localizedDescription
            }
        }
    }

    private func saveEdits() {
        guard !isSaving else { return }
        let descChanged = editDesc != descriptionText
        let coverData = pendingCoverData
        if !descChanged && coverData == nil {
            showEditSheet = false
            return
        }
        isSaving = true
        editError = ""
        let dirid = effectiveDirID
        let pid = playlist.id
        let name = playlist.name
        let nextDesc = editDesc
        let localOnly = isLikedPlaylist
        Task {
            defer { isSaving = false }
            do {
                if let coverData {
                    let savedURL = try qqAuth.saveCustomPlaylistCover(playlistID: pid, imageData: coverData)
                    coverURLOverride = savedURL.absoluteString
                    pendingCoverData = nil
                }
                if descChanged {
                    if localOnly {
                        qqAuth.saveLocalPlaylistDescription(playlistID: pid, description: nextDesc)
                    } else {
                        try await qqAuth.updatePlaylistInfo(dirid: dirid, name: name, desc: nextDesc)
                    }
                    descriptionText = nextDesc
                }
                showEditSheet = false
                ToastCenter.shared.show(localOnly ? "已保存到本地" : "已保存")
            } catch {
                editError = error.localizedDescription
            }
        }
    }

    private func load() async {
        let network = DownloadManager.shared.network
        if network.isKnown && !network.connected {
            if tracks.isEmpty, !publicRead, !isOtherAccountPlaylist, !playlist.isToplist,
               downloads.accountScope == "qq:\(qqAuth.uin)" {
                tracks = isLikedPlaylist
                    ? downloads.downloadedSongs().filter { qqAuth.likedTrackIDs.contains($0.id) }
                    : downloads.downloadedSongs(in: "qq-playlist:\(playlist.id)")
            }
            isLoading = false
            errorMessage = tracks.isEmpty ? "当前离线，暂无此歌单的缓存" : nil
            return
        }
        if tracks.isEmpty { isLoading = true }
        errorMessage = nil
        if let credentialsOverride {
            let uin = accountUinOverride ?? ""
            let loaded = await qqAuth.playlistTracks(dissid: playlist.id, credentials: credentialsOverride, uin: uin)
            tracks = loaded
            isLoading = false
            if loaded.isEmpty { errorMessage = "无法读取这个歌单（账号凭证可能已失效）" }
            return
        }
        do {
            let detail = playlist.isToplist
                ? try await qqAuth.fetchToplistDetail(topId: playlist.id)
                : try await qqAuth.fetchPlaylistDetail(dissid: playlist.id, publicRead: publicRead)
            tracks = detail.tracks
            playCount = detail.playCount
            if !isLikedPlaylist {
                descriptionText = detail.description
            }
            isLoading = false
        } catch {
            if tracks.isEmpty { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }
}
