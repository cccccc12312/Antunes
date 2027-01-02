import SwiftUI

@MainActor
final class AlbumDetailMemoryCache {
    static let shared = AlbumDetailMemoryCache()

    private var entries: [Int: AlbumDetailResponse] = [:]
    private var order: [Int] = []
    private let capacity = 40

    func cached(id: Int) -> AlbumDetailResponse? {
        entries[id]
    }

    func store(_ response: AlbumDetailResponse, for id: Int) {
        entries[id] = response
        order.removeAll { $0 == id }
        order.append(id)
        if order.count > capacity, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }
}

struct AlbumDetailView: View {
    let albumID: Int

    @State private var album: AlbumDetail?
    @State private var tracks: [Track]
    @State private var otherAlbums: [AlbumSummary] = []
    @State private var isSubscribed = false
    @State private var isLoading: Bool
    @State private var errorMessage: String?
    @State private var showFullDescription = false
    #if os(iOS)
    var coverPreference = CollectionCoverPreference()
    @State private var showGradientSearch = false
    @State private var gradientQuery = ""
    @ObservedObject private var settings = SettingsManager.shared
    @StateObject private var motionCover = MotionCoverModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var motionCoverEnabled: Bool {
        settings.motionCoverEnabled && !reduceMotion
    }
    private var activeMotionCoverURL: URL? {
        motionCoverEnabled ? motionCover.cover?.url : nil
    }
    #endif
    @State private var loadGeneration = 0
    @ObservedObject private var downloads = DownloadManager.shared

    private var player: PlayerService { PlayerService.shared }
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(albumID: Int) {
        self.albumID = albumID
        let cached = AlbumDetailMemoryCache.shared.cached(id: albumID)
        _album = State(initialValue: cached?.album)
        _tracks = State(initialValue: cached?.songs ?? [])
        _isLoading = State(initialValue: cached == nil)
    }

    private var isCompact: Bool {
        #if os(iOS)
        return LayoutSizeClass.isCompact(horizontal: horizontalSizeClass, vertical: verticalSizeClass,
                                         fallback: UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return false
        #endif
    }

    /// Only a collection with songs to show may replace the online page,
    /// otherwise an empty list would hide the error and its retry button.
    private var savedCollectionID: String? {
        let id = "album:\(albumID)"
        return downloads.downloadedSongs(in: id).isEmpty ? nil : id
    }

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else { onlineContent }
        }
        .task(id: "\(albumID):\(downloads.network.connected)") {
            if downloads.network.connected || savedCollectionID == nil { await load() }
        }
        #if os(iOS)
        .task(id: "\(album?.id ?? 0):\(tracks.first?.id ?? 0):\(motionCoverEnabled)") {
            await motionCover.load(motionCoverEnabled ? tracks.first : nil)
        }
        #endif
        .toolbar {
            if errorMessage != nil, downloads.network.connected, album != nil || savedCollectionID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }
    }

    private var onlineContent: some View {
        #if os(iOS)
        GeometryReader { geo in
            let coverStyle = coverPreference.style(landscape: geo.size.width > geo.size.height)
            let gradientStyle = CollectionGradientStyle(rawValue: coverStyle)
            if let style = gradientStyle, let album {
                gradientContent(album, width: geo.size.width, style: style,
                                landscapeLeftWidth: HomeView.splitsLandscape(geo.size) ? leftColumnWidth(geo.size.width) : nil)
            } else if gradientStyle != nil {
                Color.clear
                    .overlay {
                        if isLoading {
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .toolbarBackground(.hidden, for: .navigationBar)
            } else if HomeView.splitsLandscape(geo.size) {
                landscapeContents(width: geo.size.width)
                    .frostedNavigationBar(isWideLayout: true)
            } else {
                portraitContents
                    .frostedNavigationBar()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .background(Platform.windowBackgroundColor.ignoresSafeArea())
        #else
        portraitContents
            .navigationTitle(album?.name ?? String(localized: "专辑", bundle: AppLanguage.bundle))
        #endif
    }

    private var portraitContents: some View {
        TrackListScrollView(trackIDs: tracks.map(\.id), spacing: isCompact ? 16 : 20) {
            if let album {
                if isCompact {
                    compactHeader(album).padding(.horizontal, 16).padding(.top, 12)
                } else {
                    regularHeader(album).padding(.horizontal, Theme.Layout.contentInset).padding(.top, 16)
                }
            } else if isLoading {
                loadingHeader
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) { Task { await load() } }
                    .frame(minHeight: 400)
            }
        } rows: { layout in
            albumTrackRows(tracks, layout: layout)
        } footer: {
            albumTrackFooter
        }
    }

    private func albumTrackRows(_ visible: [Track], layout: TrackListView.Layout = .stack, queue: [Track]? = nil) -> some View {
        TrackListView(tracks: visible, source: .album(albumID),
                      context: album.map { .album(id: albumID, name: $0.name) }, layout: layout, queue: queue)
            .padding(.horizontal, isCompact ? 6 : Theme.Layout.contentInset - 10)
    }

    private var albumTrackFooter: some View {
        VStack(alignment: .leading, spacing: isCompact ? 16 : 20) {
            if !otherAlbums.isEmpty {
                SectionHeader(title: "该歌手的其他专辑")
                    .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
                    .padding(.top, 12)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                        ForEach(otherAlbums) { item in
                            let destination = Destination.album(item.id)
                            Button {
                                openDestination(destination)
                            } label: {
                                CoverCardBody(
                                    coverURL: item.picUrl?.resizedImageURL(640),
                                    title: item.name,
                                    subtitle: Formatters.date(fromMS: item.publishTime)
                                )
                            }
                            .buttonStyle(.interactiveCard)
                            .playlistPreloadBreathing(for: destination)
                        }
                        Spacer().frame(width: (isCompact ? 16 : Theme.Layout.contentInset) - 16)
                    }
                    .padding(.vertical, 6)
                }
                .compatScrollClipDisabled()
                .shelfEdgeClip()
            }
            PlayerClearanceSpacer()
        }
    }

    #if os(iOS)
    private func gradientContent(_ album: AlbumDetail, width: CGFloat, style: CollectionGradientStyle, landscapeLeftWidth: CGFloat?) -> some View {
        let query = gradientQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = query.isEmpty ? tracks : tracks.filter {
            "\($0.name) \($0.artistNames)".localizedCaseInsensitiveContains(query)
        }
        return ScrollViewReader { proxy in
            let search = {
                showGradientSearch.toggle()
                if !showGradientSearch { gradientQuery = "" }
            }
            GradientCollectionPage(
                width: width, landscapeLeftWidth: landscapeLeftWidth, coverURL: album.picUrl?.resizedImageURL(960),
                motionCoverURL: activeMotionCoverURL,
                style: style,
                title: album.name, author: album.artist?.name,
                authorLink: album.artist.map { .artist($0.id) },
                description: album.description,
                isFavorite: isSubscribed, canPlay: !tracks.isEmpty,
                play: { player.play(tracks: tracks, source: .album(albumID), context: .album(id: albumID, name: album.name)) },
                favorite: account.isLoggedIn ? { toggleSubscribe() } : nil,
                shuffle: { playShuffled(album) },
                searchLabel: "在专辑内查找", search: search,
                floatingSearchText: $gradientQuery,
                floatingSearchActive: $showGradientSearch,
                floatingSearchPlaceholder: "搜索专辑内歌曲"
            ) {
                HStack(spacing: 10) {
                    Text("\(tracks.count) 首 · \(Formatters.date(fromMS: album.publishTime))")
                        .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)", name: album.name, compact: true)
                }
                .padding(.vertical, 8)
            } rows: {
                VStack(spacing: isCompact ? 16 : 20) {
                    albumTrackRows(visible, queue: query.isEmpty ? nil : tracks)
                    albumTrackFooter
                }
                .id("albumTrackList")
            }
            .toolbar {
                if landscapeLeftWidth == nil {
                    GlassToolbarItem {
                        Button(action: search) {
                            Label("在专辑内查找", systemImage: "magnifyingglass")
                        }
                    }
                }
            }
        }
    }

    private func playShuffled(_ album: AlbumDetail) {
        player.playShuffled(tracks: tracks, source: .album(albumID),
                            context: .album(id: albumID, name: album.name))
    }

    @ViewBuilder private var collectionFavorite: some View {
        if account.isLoggedIn {
            Button { toggleSubscribe() } label: {
                Image(systemName: isSubscribed ? "checkmark" : "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isSubscribed ? Theme.accent : .primary)
                    .frame(width: 44, height: 44)
                    .background { collectionRoundGlassSurface() }
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(isSubscribed ? "取消收藏专辑" : "收藏专辑")
        }
    }

    private func leftColumnWidth(_ width: CGFloat) -> CGFloat { max(240, min(420, width * 0.42)) }

    /// 横屏：左栏封面/信息，右栏曲目，两栏各自滚动。
    @ViewBuilder private func landscapeContents(width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let album {
                        compactHeader(album).padding(.horizontal, 16).padding(.top, 12)
                    } else if isLoading {
                        loadingHeader
                    } else if let errorMessage {
                        ErrorStateView(message: errorMessage) { Task { await load() } }
                            .frame(minHeight: 240)
                    }
                    if !otherAlbums.isEmpty {
                        SectionHeader(title: "该歌手的其他专辑")
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 16) {
                                ForEach(otherAlbums) { item in
                                    let destination = Destination.album(item.id)
                                    Button {
                                        openDestination(destination)
                                    } label: {
                                        CoverCardBody(
                                            coverURL: item.picUrl?.resizedImageURL(640),
                                            title: item.name,
                                            subtitle: Formatters.date(fromMS: item.publishTime)
                                        )
                                    }
                                    .buttonStyle(.interactiveCard)
                                    .playlistPreloadBreathing(for: destination)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        .compatScrollClipDisabled()
                        .shelfEdgeClip()
                    }
                }
                .padding(.bottom, Theme.Layout.playerChromeClearance)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .compatSymmetricTopEdgeEffect()
            .frame(width: leftColumnWidth(width))

            Divider().opacity(0.3)

            TrackListScrollView(trackIDs: tracks.map(\.id), spacing: 16) {
                EmptyView()
            } rows: { layout in
                TrackListView(tracks: tracks, source: .album(albumID),
                              context: album.map { .album(id: albumID, name: $0.name) }, layout: layout)
                    .padding(.horizontal, 6)
            } footer: {
                PlayerClearanceSpacer()
            }
            .compatSymmetricTopEdgeEffect()
        }
    }
    #endif

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorMessage = nil
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let response = try await MusicAPI.album(id: albumID)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            AlbumDetailMemoryCache.shared.store(response, for: albumID)
            album = response.album
            tracks = response.songs
            isLoading = false
            if let dynamic = try? await MusicAPI.albumDynamic(id: albumID) {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                isSubscribed = dynamic.isSub ?? false
            }
            if let artistID = response.album.artist?.id,
               let albums = try? await MusicAPI.artistAlbums(id: artistID, limit: 12) {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                otherAlbums = albums.hotAlbums.filter { $0.id != albumID }
            }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Compact Header

    private func compactHeader(_ album: AlbumDetail) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                CachedAsyncImage(url: album.picUrl?.resizedImageURL(384))
                    #if os(iOS)
                    .overlay {
                        if let url = activeMotionCoverURL {
                            LoopingVideo(url: url, playing: true, onReady: {})
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    #endif
                    .frame(width: 120, height: 120)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 4)

                VStack(alignment: .leading, spacing: 6) {
                    Text(album.name)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(3)

                    if let artist = album.artist {
                        NavigationLink(value: Destination.artist(artist.id)) {
                            Text(artist.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    }

                    Text("\(tracks.count) 首 · \(Formatters.date(fromMS: album.publishTime))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if let description = album.description, !description.isEmpty {
                Button {
                    showFullDescription = true
                } label: {
                    HStack(spacing: 4) {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .sheet(isPresented: $showFullDescription) {
                    NavigationStack {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 14))
                                .padding(20)
                        }
                        .navigationTitle("专辑简介")
                        #if os(iOS)
                        .navigationBarTitleDisplayMode(.inline)
                        #endif
                        .toolbar {
                            ToolbarItem(placement: .primaryAction) {
                                Button("完成") { showFullDescription = false }
                            }
                        }
                    }
                }
            }

            // Compact Action Bar
            HStack(spacing: 10) {
                #if os(iOS)
                collectionFavorite
                #endif
                Button {
                    player.play(tracks: tracks, source: .album(albumID),
                                context: .album(id: albumID, name: album.name))
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text("播放全部 (\(tracks.count))")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(Theme.accentGradient, in: Capsule())
                    .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                }
                .buttonStyle(.pressable)
                #if os(iOS)
                CollectionShuffleButton(enabled: !tracks.isEmpty) {
                    playShuffled(album)
                }
                #endif

                DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)", name: album.name, compact: true)

                #if os(macOS)
                if account.isLoggedIn {
                    Button {
                        toggleSubscribe()
                    } label: {
                        Image(systemName: isSubscribed ? "checkmark" : "plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isSubscribed ? Theme.accent : .primary)
                            .frame(width: 38, height: 38)
                            .background(.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.pressable)
                }
                #endif
            }
        }
    }

    // MARK: - Regular Header

    private func regularHeader(_ album: AlbumDetail) -> some View {
        HStack(alignment: .bottom, spacing: 24) {
            CachedAsyncImage(url: album.picUrl?.resizedImageURL(512))
                #if os(iOS)
                .overlay {
                    if let url = activeMotionCoverURL {
                        LoopingVideo(url: url, playing: true, onReady: {})
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                #endif
                .frame(width: 200, height: 200)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 8) {
                Text(album.subType?.isEmpty == false ? album.subType! : String(localized: "专辑", bundle: AppLanguage.bundle))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Text(album.name)
                    .font(.title.weight(.bold))
                    .lineLimit(2)

                if let artist = album.artist {
                    NavigationLink(value: Destination.artist(artist.id)) {
                        Text(artist.name)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }

                Text("\(tracks.count) 首 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)

                if let description = album.description, !description.isEmpty {
                    Button {
                        showFullDescription = true
                    } label: {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showFullDescription, arrowEdge: .bottom) {
                        ScrollView {
                            Text(description)
                                .font(.system(size: 13))
                                .padding(16)
                                .frame(width: 380, alignment: .leading)
                        }
                        .frame(maxHeight: 400)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 10) {
                    #if os(iOS)
                    collectionFavorite
                    #endif
                    Button {
                        player.play(tracks: tracks, source: .album(albumID),
                                context: .album(id: albumID, name: album.name))
                    } label: {
                        Label("播放", systemImage: "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Theme.accentGradient, in: Capsule())
                            .shadow(color: Theme.accent.opacity(0.3), radius: 6, y: 2)
                    }
                    .buttonStyle(.pressable)
                    #if os(iOS)
                    CollectionShuffleButton(enabled: !tracks.isEmpty) {
                        playShuffled(album)
                    }
                    #endif

                    DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)", name: album.name)

                    #if os(macOS)
                    if account.isLoggedIn {
                        Button {
                            toggleSubscribe()
                        } label: {
                            Label(isSubscribed ? String(localized: "已收藏", bundle: AppLanguage.bundle) : String(localized: "收藏", bundle: AppLanguage.bundle),
                                  systemImage: isSubscribed ? "checkmark" : "plus")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(.primary.opacity(0.06), in: Capsule())
                        }
                        .buttonStyle(.pressable)
                    }
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 210)
    }

    private var totalDuration: String {
        let totalMS = tracks.reduce(into: 0) { $0 += $1.durationMS }
        return Formatters.longDuration(TimeInterval(totalMS) / 1000)
    }

    private func toggleSubscribe() {
        Task {
            do {
                try await MusicAPI.subscribeAlbum(id: albumID, subscribe: !isSubscribed)
                isSubscribed.toggle()
                ToastCenter.shared.show(isSubscribed ? String(localized: "已收藏专辑", bundle: AppLanguage.bundle) : String(localized: "已取消收藏", bundle: AppLanguage.bundle))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        HStack(alignment: .top, spacing: isCompact ? 14 : 24) {
            SkeletonView(cornerRadius: isCompact ? Theme.Radius.standard : Theme.Radius.large)
                .frame(width: isCompact ? 120 : 200, height: isCompact ? 120 : 200)

            VStack(alignment: .leading, spacing: 10) {
                SkeletonView(cornerRadius: 4).frame(width: 80, height: 14)
                SkeletonView(cornerRadius: 4).frame(maxWidth: isCompact ? 160 : 200, minHeight: 14, maxHeight: 14)
                SkeletonView(cornerRadius: 4).frame(width: 120, height: 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, isCompact ? 16 : Theme.Layout.contentInset)
        .padding(.top, isCompact ? 12 : 16)
    }
}
