import SwiftUI

struct ArtistDetailView: View {
    let artistID: Int

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var epsAndSingles: [AlbumSummary] = []
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var selectedTab = 0
    @State private var showAllSongs = false
    @State private var hasMoreSongs = true
    @State private var isLoadingAllSongs = false
    @State private var currentPlatform: MusicPlatform = .netease

    private var player: PlayerService { PlayerService.shared }
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isCompact: Bool {
        #if os(iOS)
        return LayoutSizeClass.isCompact(horizontal: horizontalSizeClass, vertical: verticalSizeClass,
                                         fallback: UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return false
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
            GeometryReader { geo in
                if let artist {
                    let isLandscape = HomeView.splitsLandscape(geo.size)
                    let leftWidth: CGFloat? = isLandscape ? max(240, min(420, geo.size.width * 0.42)) : nil
                    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                    let visibleSongs = query.isEmpty ? hotSongs : hotSongs.filter {
                        "\($0.name) \($0.artistNames)".localizedCaseInsensitiveContains(query)
                    }
                    let subtitle = !artist.alias.isEmpty
                        ? artist.alias.joined(separator: " / ")
                        : "\(hotSongs.count) 首热门 · \(albums.count + epsAndSingles.count) 张专辑"
                    GradientCollectionPage(
                        width: geo.size.width,
                        landscapeLeftWidth: leftWidth,
                        coverURL: artist.picUrl?.resizedImageURL(1000),
                        style: .soft,
                        portraitSquareCover: true,
                        title: artist.name,
                        artistLogoAliases: artist.alias,
                        author: subtitle,
                        description: nil,
                        isFavorite: isFollowed,
                        canPlay: !hotSongs.isEmpty,
                        play: {
                            player.play(tracks: hotSongs, source: .artist(artistID), context: .artist(id: artistID, name: artist.name))
                        },
                        favorite: account.authenticatedAccountID != nil ? { toggleFollow() } : nil,
                        shuffle: {
                            player.playShuffled(tracks: hotSongs, source: .artist(artistID), context: .artist(id: artistID, name: artist.name))
                        },
                        searchLabel: "在热门单曲内查找",
                        search: {
                            if selectedTab != 0 { selectedTab = 0 }
                            showSearch.toggle()
                            if !showSearch { searchQuery = "" }
                        },
                        floatingSearchText: $searchQuery,
                        floatingSearchActive: $showSearch,
                        floatingSearchPlaceholder: "搜索热门单曲"
                    ) {
                        HStack(spacing: 12) {
                            Picker("", selection: $selectedTab) {
                                Text("热门歌曲").tag(0)
                                Text("专辑").tag(1)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(maxWidth: 200)
                            Spacer(minLength: 4)
                            Text(selectedTab == 0
                                 ? "\(!query.isEmpty ? visibleSongs.count : max(artist.musicSize, visibleSongs.count)) 首"
                                 : "\(albums.count) 张专辑")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            blacklistMenu
                        }
                        .padding(.vertical, 6)
                    } rows: {
                        VStack(alignment: .leading, spacing: 18) {
                            if selectedTab == 0 {
                                if !visibleSongs.isEmpty {
                                    let displayedSongs = (showAllSongs || !query.isEmpty) ? visibleSongs : Array(visibleSongs.prefix(50))
                                    TrackListView(
                                        tracks: displayedSongs,
                                        style: .compact,
                                        source: .artist(artistID),
                                        context: .artist(id: artistID, name: artist.name)
                                    )
                                    .padding(.horizontal, isCompact ? 6 : Theme.Layout.contentInset - 10)
                                    if query.isEmpty && ((!showAllSongs && (visibleSongs.count > 50 || hasMoreSongs)) || (showAllSongs && hasMoreSongs)) {
                                        HStack {
                                            Spacer()
                                            Button {
                                                Task { await loadMoreSongs() }
                                            } label: {
                                                HStack(spacing: 6) {
                                                    if isLoadingAllSongs {
                                                        ProgressView().controlSize(.small)
                                                    }
                                                    Text(isLoadingAllSongs ? "加载中…" : (showAllSongs ? "加载更多" : "查看全部"))
                                                        .font(.subheadline.weight(.medium))
                                                }
                                                .padding(.horizontal, 20)
                                                .padding(.vertical, 9)
                                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(isLoadingAllSongs)
                                            Spacer()
                                        }
                                        .padding(.top, 2)
                                    }
                                }
                                if !epsAndSingles.isEmpty {
                                    SectionHeader(title: "EP 与单曲")
                                        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 16) {
                                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                                            ForEach(epsAndSingles) { albumCard($0) }
                                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                                        }
                                    }
                                }
                                if !similar.isEmpty {
                                    SectionHeader(title: "相似歌手")
                                        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 16) {
                                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                                            ForEach(similar) { sim in
                                                NavigationLink(value: Destination.artist(sim.id)) {
                                                    VStack(spacing: 8) {
                                                        CachedAsyncImage(url: sim.picUrl?.resizedImageURL(256))
                                                            .frame(width: isCompact ? 80 : 100, height: isCompact ? 80 : 100)
                                                            .clipShape(Circle())
                                                        Text(sim.name)
                                                            .font(.system(size: 12, weight: .medium))
                                                            .lineLimit(1)
                                                    }
                                                    .frame(width: isCompact ? 80 : 100)
                                                }
                                                .buttonStyle(.interactiveCard)
                                            }
                                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                                        }
                                    }
                                }
                            } else {
                                if albums.isEmpty {
                                    EmptyStateView(icon: "square.stack", title: "暂无专辑")
                                        .frame(maxWidth: .infinity, minHeight: 200)
                                } else {
                                    CardGrid {
                                        ForEach(albums) { album in
                                            albumCard(album)
                                        }
                                    }
                                    .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
                                }
                            }
                        }
                    }
                    .toolbar {
                        if leftWidth == nil {
                            GlassToolbarItem {
                                Button {
                                    if selectedTab != 0 { selectedTab = 0 }
                                    showSearch.toggle()
                                    if !showSearch { searchQuery = "" }
                                } label: {
                                    Label("在热门单曲内查找", systemImage: "magnifyingglass")
                                }
                            }
                            GlassToolbarItem {
                                ArtistPlatformSwitchMenu(
                                    artistName: artist.name,
                                    currentPlatform: currentPlatform
                                )
                            }
                        }
                    }
                } else if isLoading {
                    Color.clear
                        .overlay { ProgressView() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("")
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            #else
            portraitContents
                .navigationTitle(artist?.name ?? String(localized: "歌手", bundle: AppLanguage.bundle))
            #endif
        }
        .task(id: artistID) {
            await load()
        }
    }

    private var portraitContents: some View {
        TrackListScrollView(trackIDs: hotSongs.map(\.id), style: .compact, spacing: isCompact ? 16 : 26) {
            VStack(alignment: .leading, spacing: isCompact ? 16 : 26) {
                if let artist {
                    if isCompact {
                        compactHeader(artist).padding(.horizontal, 16).padding(.top, 12)
                    } else {
                        regularHeader(artist).padding(.horizontal, Theme.Layout.contentInset).padding(.top, 16)
                    }
                    HStack(spacing: 12) {
                        Picker("", selection: $selectedTab) {
                            Text("热门歌曲").tag(0)
                            Text("专辑").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 200)
                        Spacer(minLength: 4)
                        Text(selectedTab == 0
                             ? "\(max(artist.musicSize, hotSongs.count)) 首"
                             : "\(albums.count) 张专辑")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
                } else if isLoading {
                    loadingHeader
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) { Task { await load() } }
                        .frame(minHeight: 400)
                }
            }
        } rows: { layout in
            if selectedTab == 0 {
                TrackListView(tracks: showAllSongs ? hotSongs : Array(hotSongs.prefix(50)), style: .compact, source: .artist(artistID),
                              context: artist.map { .artist(id: artistID, name: $0.name) }, layout: layout)
                    .padding(.horizontal, isCompact ? 6 : Theme.Layout.contentInset - 10)
            } else {
                CardGrid {
                    ForEach(albums) { album in
                        albumCard(album)
                    }
                }
                .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
            }
        } footer: {
            VStack(alignment: .leading, spacing: isCompact ? 16 : 26) {
                if selectedTab == 0 && ((!showAllSongs && (hotSongs.count > 50 || hasMoreSongs)) || (showAllSongs && hasMoreSongs)) {
                    HStack {
                        Spacer()
                        Button { Task { await loadMoreSongs() } } label: {
                            HStack(spacing: 6) {
                                if isLoadingAllSongs { ProgressView().controlSize(.small) }
                                Text(isLoadingAllSongs ? "加载中…" : (showAllSongs ? "加载更多" : "查看全部"))
                                    .font(.subheadline.weight(.medium))
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoadingAllSongs)
                        Spacer()
                    }
                }

                if selectedTab == 0 && !epsAndSingles.isEmpty {
                    SectionHeader(title: "EP 与单曲")
                        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                            ForEach(epsAndSingles) { album in
                                albumCard(album)
                            }
                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                        }
                    }
                }

                if !similar.isEmpty {
                    SectionHeader(title: "相似歌手")
                        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                            ForEach(similar) { sim in
                                NavigationLink(value: Destination.artist(sim.id)) {
                                    VStack(spacing: 8) {
                                        CachedAsyncImage(url: sim.picUrl?.resizedImageURL(256))
                                            .frame(width: isCompact ? 80 : 100, height: isCompact ? 80 : 100)
                                            .clipShape(Circle())
                                        Text(sim.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                    }
                                    .frame(width: isCompact ? 80 : 100)
                                }
                                .buttonStyle(.interactiveCard)
                            }
                            Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                        }
                    }
                }
                PlayerClearanceSpacer()
            }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        showAllSongs = false
        hasMoreSongs = true
        isLoadingAllSongs = false
        currentPlatform = await ExtraPlatformRouter.shared.artistPlatform(artistID) ?? .netease
        do {
            let response = try await MusicAPI.artist(id: artistID)
            artist = response.artist
            hotSongs = response.hotSongs
            hasMoreSongs = response.hotSongs.count >= 30
            isFollowed = response.artist.followed
            isLoading = false

            var allAlbums: [AlbumSummary] = []
            var seenAlbumIDs: Set<Int> = []
            var offset = 0
            for _ in 0..<25 {
                guard let result = try? await MusicAPI.artistAlbums(id: artistID, limit: 100, offset: offset),
                      !result.hotAlbums.isEmpty else { break }
                var added = 0
                for al in result.hotAlbums where seenAlbumIDs.insert(al.id).inserted {
                    allAlbums.append(al)
                    added += 1
                }
                if result.more != true || added == 0 { break }
                offset += result.hotAlbums.count
            }
            if !allAlbums.isEmpty {
                albums = allAlbums.filter { $0.size > 1 }
                epsAndSingles = allAlbums.filter { $0.size <= 1 }
            }
            if account.isLoggedIn {
                similar = (try? await MusicAPI.similarArtists(id: artistID)) ?? []
            }
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func loadMoreSongs() async {
        guard !isLoadingAllSongs else { return }
        showAllSongs = true
        guard hasMoreSongs else { return }
        isLoadingAllSongs = true
        defer { isLoadingAllSongs = false }
        var seen = Set(hotSongs.map(\.id))
        var offset = hotSongs.count
        var more = false
        for _ in 0..<3 {
            guard let res = try? await MusicAPI.artistSongs(id: artistID, limit: 100, offset: offset),
                  !res.songs.isEmpty else {
                more = false
                break
            }
            var added = 0
            for song in res.songs where seen.insert(song.id).inserted {
                hotSongs.append(song)
                added += 1
            }
            more = (res.more == true) && added > 0
            offset += res.songs.count
            if !more { break }
        }
        hasMoreSongs = more
    }

    // MARK: - Compact Header

    private func compactHeader(_ artist: ArtistSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(384))
                    .frame(width: 100, height: 100)
                    .clipShape(Circle())
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 4)

                VStack(alignment: .leading, spacing: 5) {
                    Text(artist.name)
                        .font(.system(size: 18, weight: .bold))
                        .lineLimit(2)
                    if !artist.alias.isEmpty {
                        Text(artist.alias.joined(separator: " / "))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            // Compact Action Bar
            HStack(spacing: 10) {
                Button {
                    player.play(tracks: hotSongs, source: .artist(artistID),
                                context: .artist(id: artistID, name: artist.name))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("播放热门")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(Theme.accentGradient, in: Capsule())
                    .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                }
                .buttonStyle(.pressable)

                if account.isLoggedIn {
                    Button {
                        toggleFollow()
                    } label: {
                        Image(systemName: isFollowed ? "checkmark" : "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isFollowed ? Theme.accent : .primary)
                            .frame(width: 38, height: 38)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.pressable)
                    blacklistMenu
                }
            }
        }
    }

    // MARK: - Regular Header

    private func regularHeader(_ artist: ArtistSummary) -> some View {
        HStack(alignment: .center, spacing: 28) {
            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(512))
                .frame(width: 180, height: 180)
                .clipShape(Circle())
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 8) {
                Text("歌手")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text(artist.name)
                    .font(.largeTitle.weight(.bold))
                if !artist.alias.isEmpty {
                    Text(artist.alias.joined(separator: " / "))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                Text("\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)

                Spacer(minLength: 6)

                HStack(spacing: 10) {
                    Button {
                        player.play(tracks: hotSongs, source: .artist(artistID),
                                context: .artist(id: artistID, name: artist.name))
                    } label: {
                        Label("播放热门", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Theme.accentGradient, in: Capsule())
                            .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                    }
                    .buttonStyle(.pressable)

                    if account.isLoggedIn {
                        Button {
                            toggleFollow()
                        } label: {
                            Label(isFollowed ? String(localized: "已关注", bundle: AppLanguage.bundle) : String(localized: "关注", bundle: AppLanguage.bundle),
                                  systemImage: isFollowed ? "checkmark" : "plus")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.pressable)
                        blacklistMenu
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var blacklistMenu: some View {
        if account.authenticatedAccountID != nil, artistID > 0 {
            Menu {
                MusicBlacklistButton(target: .artist(artistID), title: "减少推荐")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(.primary.opacity(0.06), in: Circle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .accessibilityLabel("更多操作")
        }
    }

    private func albumCard(_ album: AlbumSummary) -> some View {
        let destination = Destination.album(album.id)
        return Button {
            openDestination(destination)
        } label: {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.publishYear
            )
        }
        .buttonStyle(.interactiveCard)
        .playlistPreloadBreathing(for: destination)
    }

    private func toggleFollow() {
        Task {
            do {
                try await MusicAPI.subscribeArtist(id: artistID, subscribe: !isFollowed)
                isFollowed.toggle()
                ToastCenter.shared.show(isFollowed ? String(localized: "已关注歌手", bundle: AppLanguage.bundle) : String(localized: "已取消关注", bundle: AppLanguage.bundle))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        HStack(alignment: .center, spacing: isCompact ? 14 : 24) {
            SkeletonView(cornerRadius: isCompact ? 50 : 90)
                .clipShape(Circle())
                .frame(width: isCompact ? 100 : 180, height: isCompact ? 100 : 180)

            VStack(alignment: .leading, spacing: 10) {
                SkeletonView(cornerRadius: 4).frame(maxWidth: isCompact ? 150 : 180, minHeight: 14, maxHeight: 14)
                SkeletonView(cornerRadius: 4).frame(width: 100, height: 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
        .padding(.top, isCompact ? 12 : 16)
    }
}

/// 歌手页右上角「切换平台」菜单：支持在汽水、网易云、QQ、酷狗、波点之间按歌手名快速切换。
struct ArtistPlatformSwitchMenu: View {
    let artistName: String
    let currentPlatform: MusicPlatform
    @Environment(\.openDestination) private var openDestination
    @Environment(\.replaceDestination) private var replaceDestination
    @State private var switching = false

    private func navigateReplacing(_ destination: Destination) {
        if let replaceDestination {
            replaceDestination(destination)
        } else {
            openDestination(destination)
        }
    }

    private static let orderedPlatforms: [MusicPlatform] = [
        .qishui, .netease, .qq, .kugou, .bodian, .spotify, .appleMusic
    ]

    var body: some View {
        Menu {
            Section("切换平台") {
                ForEach(Self.orderedPlatforms) { platform in
                    Button {
                        guard platform != currentPlatform, !switching else { return }
                        Task { await switchTo(platform) }
                    } label: {
                        if platform == currentPlatform {
                            Label(platform.displayName, systemImage: "checkmark")
                        } else {
                            Text(platform.displayName)
                        }
                    }
                }
            }
        } label: {
            if switching {
                ProgressView()
                    .controlSize(.small)
            } else {
                Label("切换平台", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .accessibilityLabel("切换平台")
    }

    @MainActor
    private func switchTo(_ target: MusicPlatform) async {
        let trimmed = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switching = true
        defer { switching = false }
        let normalizedTarget = trimmed.lowercased()

        switch target {
        case .qq:
            let hits = await QQMusicAuth.shared.searchArtists(query: trimmed, limit: 10)
            let picked = hits.first { $0.name.lowercased() == normalizedTarget && !$0.mid.isEmpty }
                ?? hits.first { !$0.mid.isEmpty }
            guard let picked else {
                ToastCenter.shared.show("在\(target.displayName)未找到歌手「\(trimmed)」")
                return
            }
            navigateReplacing(.qqTrackArtist(ArtistRef(id: Int(picked.id) ?? 0, name: picked.name, qqMid: picked.mid)))

        case .netease:
            do {
                let res = try await MusicAPI.search(trimmed, type: .artists, limit: 10, useActivePlatform: false)
                let hits = res.artists ?? []
                let picked = hits.first { $0.name.lowercased() == normalizedTarget } ?? hits.first
                guard let picked else {
                    ToastCenter.shared.show("在\(target.displayName)未找到歌手「\(trimmed)」")
                    return
                }
                navigateReplacing(.artist(picked.id))
            } catch {
                ToastCenter.shared.show("切换\(target.displayName)失败：\(error.localizedDescription)")
            }

        case .qishui, .kugou, .bodian, .spotify, .appleMusic:
            do {
                let res = try await ExtraPlatformRouter.shared.search(trimmed, type: .artists, limit: 10, offset: 0, platform: target)
                let hits = res.artists ?? []
                let picked = hits.first { $0.name.lowercased() == normalizedTarget } ?? hits.first
                guard let picked else {
                    ToastCenter.shared.show("在\(target.displayName)未找到歌手「\(trimmed)」")
                    return
                }
                navigateReplacing(.artist(picked.id))
            } catch {
                ToastCenter.shared.show("切换\(target.displayName)失败：\(error.localizedDescription)")
            }
        }
    }
}
