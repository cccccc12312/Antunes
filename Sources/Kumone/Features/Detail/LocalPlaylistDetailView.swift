import SwiftUI

struct LocalPlaylistDeletionMenu: ViewModifier {
    let playlist: LocalPlaylist
    @State private var confirming = false

    func body(content: Content) -> some View {
        content
            .appContextMenu(playlist.name) {
                Button("删除歌单", role: .destructive) { confirming = true }
            }
            .confirmationDialog("删除本地聚合歌单「\(playlist.name)」？", isPresented: $confirming, titleVisibility: .visible) {
                Button("删除歌单", role: .destructive) {
                    _ = LocalPlaylistStore.shared.deletePlaylist(id: playlist.id)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后也会通过 iCloud 从其他设备同步移除。")
            }
    }
}

struct LocalPlaylistsListView: View {
    @ObservedObject private var store = LocalPlaylistStore.shared
    @ObservedObject private var allLikedModel = AllPlatformLikedModel.shared
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @AppStorage("libraryShowsCreatedPlaylists") private var showsCreated = true
    @AppStorage("allLikedInCreated") private var allLikedInCreated = false
    private var visiblePlaylists: [LocalPlaylist] {
        #if os(iOS)
        store.playlists.filter { !showsCreated || $0.inCreated != true }
        #else
        store.playlists
        #endif
    }
    private var showAllLikedInLocal: Bool {
        #if os(iOS)
        !allLikedInCreated || !showsCreated
        #else
        true
        #endif
    }
    @State private var showNewAlert = false
    @State private var newName = ""

    var body: some View {
        List {
            if showAllLikedInLocal {
                Section {
                    HStack(spacing: 8) {
                        NavigationLink(value: Destination.allPlatformLiked) {
                            HStack(spacing: 12) {
                                Group {
                                    if let url = allLikedModel.rowCoverURL {
                                        CachedAsyncImage(url: url, animated: false) {
                                            ZStack {
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .fill(Color.pink.opacity(0.14))
                                                Image(systemName: "heart.fill")
                                                    .font(.system(size: 18))
                                                    .foregroundStyle(.pink)
                                            }
                                        }
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.pink.opacity(0.14))
                                            Image(systemName: "heart.fill")
                                                .font(.system(size: 18))
                                                .foregroundStyle(.pink)
                                        }
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("全平台收藏")
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("本地聚合 · 自动汇总各平台收藏")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            toggleAllLikedCreated()
                        } label: {
                            Text(allLikedInCreated ? "移回本地" : "移到创建")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Theme.accent.opacity(0.12), in: Capsule())
                                .fixedSize()
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(allLikedInCreated ? "将全平台收藏移回本地聚合" : "将全平台收藏移到创建的歌单")
                    }
                }
            }
            if visiblePlaylists.isEmpty {
                Section {
                    Button {
                        showNewAlert = true
                    } label: {
                        Label("创建本地聚合歌单", systemImage: "plus.circle")
                            .font(.subheadline)
                    }
                } footer: {
                    Text("可在任意平台歌曲菜单中「收藏到歌单」加入本地聚合歌单。")
                }
            } else {
                ForEach(visiblePlaylists) { lp in
                    HStack(spacing: 8) {
                        NavigationLink(value: Destination.localPlaylist(lp.id)) {
                            HStack(spacing: 12) {
                                Group {
                                    if let url = lp.coverURL {
                                        CachedAsyncImage(url: url.absoluteString.resizedImageURL(120), animated: false)
                                    } else {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Theme.accent.opacity(0.14))
                                            Image(systemName: "square.stack.3d.up.fill")
                                                .font(.system(size: 16))
                                                .foregroundStyle(Theme.accent)
                                        }
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(lp.name)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("本地聚合 · \(lp.entries.count) 首")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .modifier(LocalPlaylistDeletionMenu(playlist: lp))
                        Button {
                            toggleCreated(lp)
                        } label: {
                            Text(lp.inCreated == true ? "移回本地" : "移到创建")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Theme.accent.opacity(0.12), in: Capsule())
                                .fixedSize()
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(lp.inCreated == true ? "将歌单移回本地聚合" : "将歌单移到创建的歌单")
                    }
                }
            }
        }
        .navigationTitle("本地聚合")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { allLikedModel.load() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newName = ""
                    showNewAlert = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建本地聚合歌单")
            }
        }
        .alert("新建本地聚合歌单", isPresented: $showNewAlert) {
            TextField("歌单名称", text: $newName)
            Button("取消", role: .cancel) { newName = "" }
            Button("创建") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                newName = ""
                guard !name.isEmpty else { return }
                guard let created = store.createPlaylist(name: name) else { return }
                ToastCenter.shared.show("已创建本地聚合歌单「\(created.name)」")
            }
        }
    }

    private func toggleCreated(_ lp: LocalPlaylist) {
        let target = lp.inCreated != true
        guard store.setInCreated(id: lp.id, inCreated: target) else { return }
        if target {
            PlaylistOrderStore.moveToFront("local:\(lp.id)", for: createdOrderPlatform)
            ToastCenter.shared.show(showsCreated ? "已移到创建的歌单，可在该分组排序" : "已移动，请在设置中展示创建的歌单")
        } else {
            ToastCenter.shared.show("已移回本地聚合")
        }
    }

    private func toggleAllLikedCreated() {
        allLikedInCreated.toggle()
        if allLikedInCreated {
            PlaylistOrderStore.moveToFront("local:all-platform-liked", for: createdOrderPlatform)
            ToastCenter.shared.show(showsCreated ? "已移到创建的歌单，可在该分组排序" : "已移动，请在设置中展示创建的歌单")
        } else {
            ToastCenter.shared.show("已移回本地聚合")
        }
    }

    /// 与「我的」页创建分组和排序面板使用的平台键保持一致。
    private var createdOrderPlatform: String {
        if account.hasAuthCookie { return "netease" }
        if qqAuth.isLoggedIn { return "qq" }
        if extraAuth.isLoggedIn { return "netease" }
        return "guest"
    }
}

struct LocalPlaylistDetailView: View {
    let playlistID: String

    @ObservedObject private var store = LocalPlaylistStore.shared
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.miniPlayerFrame) private var miniPlayerFrame
    @Environment(\.floatingChromeClearance) private var floatingChromeClearance
    private var coverPreference = CollectionCoverPreference()
    @State private var locateTrackID: String?
    @State private var locateRequest = 0
    @State private var playlistWasDeleted = false
    #endif
    @State private var isSelecting = false
    @State private var selectedEntryIDs: Set<String> = []
    @State private var searchText = ""
    @State private var showSearch = false
    @State private var resultsFocused = false
    @State private var showRenameAlert = false
    @State private var showDeleteConfirm = false
    @State private var pendingEntryRemoval: LocalPlaylistEntry?
    @State private var draftName = ""
    @State private var draftDesc = ""

    private var queueOrigin: QueuePlaylistOrigin? {
        playlist.map { QueuePlaylistOrigin(platform: "本地聚合", name: $0.name, target: .local(playlistID)) }
    }

    private var playlist: LocalPlaylist? {
        store.playlist(id: playlistID)
    }

    // Page-scoped derived arrays. A store write (including a sync merge)
    // invalidates both the complete queue and the last search result.
    private final class Rows {
        private var playlistID: String?
        private var revision: UInt64?
        private var query: String?
        private(set) var tracks: [Track] = []
        private(set) var entries: [LocalPlaylistEntry] = []
        private(set) var visibleTracks: [Track] = []

        func update(_ playlist: LocalPlaylist, revision: UInt64, search: String) {
            if playlistID != playlist.id || self.revision != revision {
                playlistID = playlist.id
                self.revision = revision
                tracks = playlist.activeTracks
                query = nil
            }
            let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard q != query else { return }
            query = q
            guard !q.isEmpty else {
                entries = playlist.entries
                visibleTracks = tracks
                return
            }
            entries = playlist.entries.filter {
                $0.track.name.localizedCaseInsensitiveContains(q)
                    || $0.track.artistNames.localizedCaseInsensitiveContains(q)
                    || $0.track.album.name.localizedCaseInsensitiveContains(q)
                    || $0.originPlatform.shortBadge.localizedCaseInsensitiveContains(q)
            }
            visibleTracks = entries.map(\.track)
        }
    }

    @State private var rows = Rows()

    private func snapshot(for playlist: LocalPlaylist) -> (tracks: [Track], entries: [LocalPlaylistEntry], visibleTracks: [Track]) {
        rows.update(playlist, revision: store.revision, search: searchText)
        return (rows.tracks, rows.entries, rows.visibleTracks)
    }

    private var entries: [LocalPlaylistEntry] {
        guard let playlist else { return [] }
        return snapshot(for: playlist).entries
    }

    var body: some View {
        Group {
            if let playlist {
                content(for: playlist)
            } else {
                EmptyStateView(icon: "music.note.list", title: "歌单不存在或已删除")
            }
        }
        #if os(macOS)
        .navigationTitle(playlist?.name ?? "本地聚合歌单")
        #endif
        #if os(iOS)
        .playlistEdgeBackOnIOS16()
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .sheet(isPresented: $showRenameAlert, onDismiss: {
            if playlistWasDeleted { dismiss() }
        }) {
            if let playlist {
                LocalPlaylistEditor(playlist: playlist) {
                    playlistWasDeleted = true
                }
            }
        }
        #else
        .alert("编辑本地聚合歌单", isPresented: $showRenameAlert) {
            TextField("歌单名称", text: $draftName)
            TextField("简介（可选）", text: $draftDesc)
            Button("取消", role: .cancel) {}
            Button("保存") {
                store.renamePlaylist(id: playlistID, name: draftName, description: draftDesc)
            }
        }
        #endif
        .confirmationDialog("删除此本地聚合歌单？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除歌单", role: .destructive) {
                guard store.deletePlaylist(id: playlistID) else { return }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后也会通过 iCloud 从其他设备同步移除。")
        }
        .alert(item: $pendingEntryRemoval) { entry in
            Alert(title: Text("从歌单中删除？"),
                  message: Text("仅从当前歌单移除《\(entry.track.name)》，保留本地下载。"),
                  primaryButton: .destructive(Text("删除")) {
                      store.removeEntry(id: entry.id, from: playlistID)
                  }, secondaryButton: .cancel())
        }
    }

    @ViewBuilder
    private func content(for playlist: LocalPlaylist) -> some View {
        let (tracks, filtered, visibleTracks) = snapshot(for: playlist)
        #if os(iOS)
        ScrollViewReader { proxy in
            GeometryReader { geo in
                let isLandscape = HomeView.splitsLandscape(geo.size)
                let leftWidth = isLandscape ? max(240, min(420, geo.size.width * 0.42)) : nil
                let styleRaw = coverPreference.style(landscape: geo.size.width > geo.size.height)
                let gradientStyle = CollectionGradientStyle(rawValue: styleRaw)
                Group {
                    if let gradientStyle {
                        GradientCollectionPage(
                            width: geo.size.width,
                            landscapeLeftWidth: leftWidth,
                            coverURL: playlist.coverURL?.absoluteString.resizedImageURL(1200) ?? playlist.coverURL,
                            style: gradientStyle,
                            portraitSquareCover: true,
                            pinsTools: isSelecting,
                            coverFlowItems: gradientStyle == .coverFlow ? tracks.map { track in
                                CoverFlowStripItem(
                                    id: String(track.id),
                                    coverURL: track.album.picUrl?.resizedImageURL(768),
                                    title: track.name,
                                    subtitle: track.artistNames
                                )
                            } : [],
                            coverFlowOpen: { index in
                                guard tracks.indices.contains(index) else { return }
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                player.play(tracks: tracks, source: .playlist(0), origin: queueOrigin,
                                            startAt: tracks[index],
                                            context: .playlist(id: 0, name: playlist.name))
                            },
                            locateCurrent: {
                                searchText = ""
                                showSearch = false
                                guard let id = player.currentTrack?.id,
                                      let entryID = entries.first(where: { $0.track.id == id })?.id else { return }
                                locateTrackID = entryID
                                locateRequest += 1
                            },
                            canLocateCurrent: player.currentTrack.map { track in tracks.contains { $0.id == track.id } } ?? false,
                            title: playlist.name,
                            author: "本地聚合",
                            description: playlist.description.isEmpty ? nil : playlist.description,
                            editDescription: { showRenameAlert = true },
                            canPlay: !tracks.isEmpty,
                            play: {
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                player.play(tracks: tracks, source: .playlist(0), origin: queueOrigin, context: .playlist(id: 0, name: playlist.name))
                            },
                            shuffle: {
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                player.playShuffled(tracks: tracks, source: .playlist(0), origin: queueOrigin, context: .playlist(id: 0, name: playlist.name))
                            },
                            searchLabel: "在歌单内查找",
                            search: {
                                showSearch.toggle()
                                if !showSearch { searchText = "" }
                            },
                            floatingSearchText: $searchText,
                            floatingSearchActive: $showSearch,
                            floatingSearchPlaceholder: "搜索歌单内歌曲"
                        ) {
                            if isSelecting { selectionBar(playlist) }
                            else { actionTools(playlist: playlist, tracks: tracks, landscapeLeftWidth: leftWidth) }
                        } rows: {
                            trackRows(tracks: tracks, filtered: filtered, visibleTracks: visibleTracks)
                                .id("playlistTop")
                        }
                        .overlay {
                            if leftWidth == nil {
                                GeometryReader { overlayGeo in
                                    let clearance = miniPlayerFrame.map { max(0, overlayGeo.frame(in: .global).maxY - $0.minY) }
                                        ?? floatingChromeClearance ?? Theme.Layout.playerChromeClearance
                                    PlaylistLocateButton(trackIDs: Set(tracks.map(\.id))) { id in
                                        searchText = ""
                                        showSearch = false
                                        guard let entryID = entries.first(where: { $0.track.id == id })?.id else { return }
                                        locateTrackID = entryID
                                        locateRequest += 1
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                    .padding(.trailing, 16)
                                    .padding(.bottom, clearance + 24)
                                }
                            }
                        }
                    } else if showSearch {
                        LocalPlaylistSearchResults(text: $searchText, presented: $showSearch, focused: $resultsFocused, hint: "搜索歌单内歌曲") {
                            trackRows(tracks: tracks, filtered: filtered, visibleTracks: visibleTracks)
                        }
                    } else {
                        classicScrollContent(playlist: playlist, tracks: tracks, filtered: filtered, visibleTracks: visibleTracks)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if gradientStyle == nil && isSelecting {
                        selectionBar(playlist).padding(.horizontal, 16).background(.regularMaterial)
                    }
                }
                .onChange(of: showSearch) { visible in
                    resultsFocused = visible && gradientStyle == nil
                }
                .onChange(of: gradientStyle) { _ in resultsFocused = false }
                .navigationTitle(gradientStyle == nil && !showSearch ? playlist.name : "")
                .toolbar {
                    if gradientStyle != nil && leftWidth == nil {
                        GlassToolbarItem {
                            Button {
                                showSearch.toggle()
                                if !showSearch { searchText = "" }
                            } label: {
                                Label("在歌单内查找", systemImage: "magnifyingglass")
                            }
                            .accessibilityIdentifier("playlistSearchButton")
                        }
                    }
                    if gradientStyle != nil && (leftWidth == nil || gradientStyle != .coverFlow) {
                        ToolbarItem(placement: .principal) {
                            Text("搜索歌单内歌曲")
                                .font(.headline)
                                .lineLimit(1)
                                .opacity(showSearch ? 1 : 0)
                                .animation(.easeOut(duration: 0.18), value: showSearch)
                        }
                    }
                }
                .toolbarBackground(gradientStyle != nil ? .hidden : .automatic, for: .navigationBar)
            }
            .onChange(of: locateRequest) { _ in
                guard let id = locateTrackID else { return }
                DispatchQueue.main.async {
                    withAnimation(AppAnimation.standard) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
        #else
        classicScrollContent(playlist: playlist, tracks: tracks, filtered: filtered, visibleTracks: visibleTracks)
        #endif
    }

    @ViewBuilder
    private func actionTools(playlist: LocalPlaylist, tracks: [Track], landscapeLeftWidth: CGFloat? = nil) -> some View {
        #if os(iOS)
        HStack(spacing: 10) {
            Text("\(tracks.count) 首")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            selectToggleButton()
            DownloadCollectionButton(tracks: tracks, owner: "local:\(playlist.id)", name: playlist.name,
                                     enabled: !tracks.isEmpty, compact: true)
        }
        .padding(.top, 8)
        .padding(.bottom, landscapeLeftWidth == nil ? 4 : 8)
        #else
        HStack(spacing: 10) {
            Text("\(tracks.count) 首")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                draftName = playlist.name
                draftDesc = playlist.description
                showRenameAlert = true
            } label: {
                Image(systemName: "pencil")
                    .font(.footnote.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Image(systemName: "trash")
                    .font(.footnote.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 6)
        #endif
    }

    #if os(iOS)
    private func selectToggleButton() -> some View {
        Button {
            withAnimation(AppAnimation.standard) {
                isSelecting.toggle()
                if !isSelecting { selectedEntryIDs = [] }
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
        .accessibilityIdentifier("playlist-select-toggle")
    }
    #endif

    #if os(iOS)
    private func selectionBar(_ playlist: LocalPlaylist) -> some View {
        let selected = { playlist.entries.filter { selectedEntryIDs.contains($0.id) }.map(\.track) }
        return PlaylistSelectionBar(isSelecting: $isSelecting, selectedIDs: $selectedEntryIDs,
            selectedTrackList: selected,
            toggleSelectAll: {
                let all = Set(entries.map(\.id))
                if selectedEntryIDs.isSuperset(of: all) { selectedEntryIDs.subtract(all) }
                else { selectedEntryIDs.formUnion(all) }
            },
            downloadSelection: {
                let tracks = selected()
                let downloads = DownloadManager.shared
                MeteredDownloadCenter.shared.request(bulk: true, count: tracks.count, network: downloads.network) { metered in
                    Task {
                        await downloads.enqueue(tracks: tracks, owner: "local:\(playlist.id)", name: playlist.name,
                                                quality: settings.downloadQuality.rawValue, allowsMetered: metered)
                    }
                }
            },
            likeSelection: {
                let tracks = selected()
                Task {
                    let account = AccountStore.shared
                    for track in tracks where !account.isLiked(track) {
                        await account.toggleLike(track: track, chooseAccount: false)
                    }
                }
            },
            deleteSelection: {
                let ids = selectedEntryIDs
                guard !ids.isEmpty else { return }
                for id in ids {
                    store.removeEntry(id: id, from: playlistID)
                }
                withAnimation(AppAnimation.standard) {
                    selectedEntryIDs = []
                    isSelecting = false
                }
                ToastCenter.shared.show("已删除 \(ids.count) 首")
            })
    }
    #endif

    @ViewBuilder
    private func trackRows(tracks: [Track], filtered: [LocalPlaylistEntry], visibleTracks: [Track]) -> some View {
        VStack(spacing: 12) {
            #if os(macOS)
            if showSearch {
                TextField("搜索歌曲 / 歌手 / 平台", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 16)
            }
            #endif
            if filtered.isEmpty {
                EmptyStateView(icon: "music.note.list", title: tracks.isEmpty ? "暂无歌曲" : "没有匹配的歌曲", subtitle: tracks.isEmpty ? "可在任意平台歌曲菜单中「收藏到歌单」加入" : nil)
                    .padding(.vertical, 32)
            } else {
                TrackListView(tracks: visibleTracks, origin: queueOrigin,
                              localSelection: isSelecting ? $selectedEntryIDs : nil,
                              localEntries: filtered, onLocalRemoval: { pendingEntryRemoval = $0 })
                    #if os(iOS)
                    .environment(\.editPlaylistTracks, { isSelecting = true })
                    #endif
                    .padding(.horizontal, Theme.Layout.contentInset - 10)
            }
        }
    }

    private func classicScrollContent(playlist: LocalPlaylist, tracks: [Track], filtered: [LocalPlaylistEntry], visibleTracks: [Track]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 16) {
                    Group {
                        if let url = playlist.coverURL?.absoluteString.resizedImageURL(480) ?? playlist.coverURL {
                            CachedAsyncImage(url: url, animated: false)
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Theme.accent.opacity(0.14))
                                Image(systemName: "square.stack.3d.up.fill")
                                    .font(.system(size: 32))
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .frame(width: 112, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(playlist.name)
                            .font(.title3.bold())
                            .lineLimit(2)
                        #if os(iOS)
                        Button {
                            showRenameAlert = true
                        } label: {
                            HStack(spacing: 4) {
                                Text("本地聚合")
                                Image(systemName: "arrow.right")
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开歌单编辑")
                        #else
                        Text("本地聚合")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        #endif
                        if !playlist.description.isEmpty {
                            Text(playlist.description)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 8) {
                            Button {
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                player.play(tracks: tracks, source: .playlist(0), origin: queueOrigin, context: .playlist(id: 0, name: playlist.name))
                            } label: {
                                Label("播放全部", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(tracks.isEmpty)
                            .dualPlaylistMenu {
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                PlayerService.shared.play(tracks: tracks, source: .playlist(0), origin: queueOrigin, context: .playlist(id: 0, name: playlist.name))
                            }
                            Button {
                                for e in playlist.entries { e.hydratePlaybackMetadata() }
                                player.playShuffled(tracks: tracks, source: .playlist(0), origin: queueOrigin, context: .playlist(id: 0, name: playlist.name))
                            } label: {
                                Label("随机播放", systemImage: "shuffle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(tracks.isEmpty)
                            Button {
                                showSearch.toggle()
                            } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                if !isSelecting { actionTools(playlist: playlist, tracks: tracks).padding(.horizontal, 16) }
                trackRows(tracks: tracks, filtered: filtered, visibleTracks: visibleTracks)
                PlayerClearanceSpacer()
            }
            .padding(.bottom, 24)
        }
    }
}

#if os(iOS)
/// Keep the field visible even when the landscape cover carousel replaces the song list.
struct LocalPlaylistSearchResults<Rows: View>: View {
    @Binding var text: String
    @Binding var presented: Bool
    @Binding var focused: Bool
    let hint: String
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        VStack(spacing: 0) {
            ListSearchBar(text: $text, isFocused: $focused, placeholder: hint, hint: hint) {
                focused = false
                text = ""
                presented = false
            }
            .padding(.horizontal, 12)
            ScrollView {
                rows()
                PlayerClearanceSpacer()
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }
}
#endif
