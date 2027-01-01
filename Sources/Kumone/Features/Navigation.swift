import SwiftUI

extension Notification.Name {
    static let showDownloadedMusic = Notification.Name("Kumone.showDownloadedMusic")
}

#if os(iOS)
private struct FloatingChromeClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var floatingChromeClearance: CGFloat? {
        get { self[FloatingChromeClearanceKey.self] }
        set { self[FloatingChromeClearanceKey.self] = newValue }
    }
}


private struct MiniPlayerFrameKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

extension EnvironmentValues {
    /// 迷你播放条在屏幕坐标系里的矩形（0 点为屏幕左上角）。详情页用它把封面
    /// 拉到「屏幕顶 → 播放控制器中线」，并把文字块压到播放条上沿之上。
    var miniPlayerFrame: CGRect? {
        get { self[MiniPlayerFrameKey.self] }
        set { self[MiniPlayerFrameKey.self] = newValue }
    }
}
#endif

private struct OpenLoginKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenDestinationKey: EnvironmentKey {
    static let defaultValue: (Destination) -> Void = { _ in }
}

private struct ReplaceDestinationKey: EnvironmentKey {
    static let defaultValue: ((Destination) -> Void)? = nil
}

private struct PresentSettingsSheetKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct OpenSearchKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

private struct CloseSearchKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var openLogin: () -> Void {
        get { self[OpenLoginKey.self] }
        set { self[OpenLoginKey.self] = newValue }
    }

    /// iOS: presents the Settings sheet from the app's root view. A sheet
    /// presented from inside a tab is re-hosted when the tab view updates,
    /// which reset its navigation (a pushed page popped back to the root).
    var presentSettingsSheet: () -> Void {
        get { self[PresentSettingsSheetKey.self] }
        set { self[PresentSettingsSheetKey.self] = newValue }
    }

    var openDestination: (Destination) -> Void {
        get { self[OpenDestinationKey.self] }
        set { self[OpenDestinationKey.self] = newValue }
    }

    var replaceDestination: ((Destination) -> Void)? {
        get { self[ReplaceDestinationKey.self] }
        set { self[ReplaceDestinationKey.self] = newValue }
    }

    /// iOS: 从「我的」页的搜索按钮切到搜索板块（并回到搜索根页）。
    var openSearch: () -> Void {
        get { self[OpenSearchKey.self] }
        set { self[OpenSearchKey.self] = newValue }
    }

    /// iOS: 搜索页右上角的关闭按钮——先退回搜索根页，否则回到上一个板块。
    var closeSearch: () -> Void {
        get { self[CloseSearchKey.self] }
        set { self[CloseSearchKey.self] = newValue }
    }
}

/// 记录正在主页/精选页预加载等待进入的歌单/专辑目标，用于驱动对应卡片的呼吸动画。
@MainActor
final class PreloadingDestinationStore: ObservableObject {
    static let shared = PreloadingDestinationStore()
    static let dipDuration: TimeInterval = 0.14
    static let halfCycleDuration: TimeInterval = 0.56

    @Published var activeDestination: Destination?
    private var startedAt: TimeInterval?

    func begin(_ destination: Destination) {
        activeDestination = destination
        startedAt = ProcessInfo.processInfo.systemUptime
    }

    func clear(ifMatching destination: Destination? = nil) {
        if let destination, activeDestination != destination { return }
        activeDestination = nil
        startedAt = nil
    }

    /// 若当前正在播放呼吸动画，则等待本轮呼吸走完（到达最小→最大的最高点）再返回，避免打断动画。
    func waitForCurrentCyclePeak(ifMatching destination: Destination) async {
        guard activeDestination == destination, let startedAt else { return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        let firstPeak = Self.dipDuration + Self.halfCycleDuration
        let fullCycle = Self.halfCycleDuration * 2
        let remaining: TimeInterval
        if elapsed <= firstPeak {
            remaining = firstPeak - elapsed
        } else {
            let cycles = ceil((elapsed - firstPeak) / fullCycle)
            remaining = max(0, firstPeak + cycles * fullCycle - elapsed)
        }
        if remaining > 0.01 {
            try? await Task.sleep(for: .milliseconds(Int((remaining * 1000).rounded())))
        }
    }
}

struct PlaylistPreloadBreathingModifier: ViewModifier {
    let destination: Destination
    @ObservedObject private var store = PreloadingDestinationStore.shared
    @State private var scale: CGFloat = 1.0

    private var isLoading: Bool {
        store.activeDestination == destination
    }

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .onChange(of: isLoading) { loading in
                if loading {
                    withAnimation(.easeInOut(duration: PreloadingDestinationStore.dipDuration)) {
                        scale = 0.95
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + PreloadingDestinationStore.dipDuration) {
                        guard store.activeDestination == destination else { return }
                        withAnimation(.easeInOut(duration: PreloadingDestinationStore.halfCycleDuration).repeatForever(autoreverses: true)) {
                            scale = 1.035
                        }
                    }
                } else {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        scale = 1.0
                    }
                }
            }
            .onDisappear {
                scale = 1.0
            }
    }
}

extension View {
    /// 点击歌单后、进入前的等待期间，给歌单卡片加上放大缩小的呼吸动画。
    func playlistPreloadBreathing(for destination: Destination) -> some View {
        modifier(PlaylistPreloadBreathingModifier(destination: destination))
    }
}

struct PlayerChromeModifier: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    let geometry: MainColumnGeometry

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) {
                MainColumnPlayerBar(geometry: geometry)
            }
            .overlay(alignment: .trailing) {
                rightPanel
            }
            .animation(AppAnimation.standard, value: player.activePanel)
    }

    @ViewBuilder
    private var rightPanel: some View {
        if let panel = player.activePanel {
            Group {
                switch panel {
                case .lyrics:
                    LyricsPanel()
                case .queue:
                    QueuePanel()
                }
            }
            .padding(.top, 12)
            .padding(.bottom, Theme.Layout.playerChromeClearance + 10)
            .padding(.trailing, 16)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
    }
}

private struct MainColumnPlayerBar: View {
    @ObservedObject var geometry: MainColumnGeometry

    var body: some View {
        PlayerBar().frame(width: geometry.layout.width)
    }
}

enum SidebarItem: Hashable {
    case downloaded
    case home
    case explore
    case fm
    case search
    case likedSongs
    case localPlaylists
    case daily
    case recents
    case listeningRank
    case collections
    case cloud
    case playlist(Int)
    #if os(iOS)
    case createdPlaylist(Int)
    #endif
}

struct QueuePlaylistOrigin: Hashable {
    enum Target: Hashable {
        case playlist(Int, MusicPlatform, chart: Bool, radar: Bool, liked: Bool, owner: OtherAccountPlaylist?)
        case qq(QQMusicAuth.PlaylistSummary, publicRead: Bool, accountID: String?, ownerName: String?)
        case local(String)
        case liked
    }
    let platform: String
    let name: String
    let target: Target

    static func playlist(_ detail: PlaylistDetail, platform: MusicPlatform, chart: Bool = false) -> Self {
        Self(platform: platform.displayName, name: detail.name,
             target: .playlist(detail.id, platform, chart: chart || !(detail.toplistType ?? "").isEmpty,
                               radar: false, liked: false, owner: nil))
    }

    var label: String { "（\(platform)：\(name)）" }
}

enum Destination: Hashable {
    case downloaded, downloadTasks
    case playlist(Int)
    case recommendedPlaylist(Int, MusicPlatform, chart: Bool = false, radar: Bool = false)
    case recommendationSongs(MusicPlatform, roaming: Bool)
    #if os(iOS)
    case queuePlaylist(QueuePlaylistOrigin.Target, Int?, MusicPlatform?, UUID)
    case createdPlaylist(Int)
    case createdQQPlaylist(QQMusicAuth.PlaylistSummary)
    case otherCreatedPlaylist(OtherAccountPlaylist)
    case createdQQSavedPlaylist(OtherAccountPlaylistsModel.QqRow)
    #endif
    case chartPlaylist(Int)
    case radarPlaylist(Int)
    case qqTrackAlbum(QQMusicAuth.AlbumSummary)
    case qqTrackArtist(ArtistRef)
    case album(Int)
    case artist(Int)
    case daily
    case localPlaylists
    case localPlaylist(String)
    case allPlatformLiked
    case toplists
    case recents
    case collections
    case cloud
    case search(String)
    case listeningRank
    case messages
    case conversation(Int, String, Int)
}

extension Array where Element == Destination {
    #if os(iOS)
    func prefersCurrentOfficial(onHome: Bool) -> Bool {
        if onHome && !contains(where: { if case .search = $0 { true } else { false } }) { return true }
        switch last {
        case .createdPlaylist, .otherCreatedPlaylist, .createdQQPlaylist, .createdQQSavedPlaylist: return true
        default: return false
        }
    }
    #endif

    mutating func appendIfNotCurrent(_ destination: Destination) {
        guard last != destination else { return }
        #if os(iOS)
        if case .queuePlaylist(let target, _, _, _) = destination,
           case .queuePlaylist(let previous, _, _, _) = last, target == previous {
            removeLast()
        }
        #endif
        append(destination)
    }
}

/// Registers all shared navigation destinations on a stack.
struct DestinationsModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: Destination.self) { destination in
            Group {
                switch destination {
                case .downloaded:
                    DownloadedMusicView()
                case .downloadTasks:
                    DownloadTasksView()
                case .playlist(let id):
                    PlaylistDetailView(playlistID: id)
                case .recommendedPlaylist(let id, let platform, let chart, let radar):
                    PlaylistDetailView(playlistID: id, recommendationContext: radar ? .radar : nil,
                                       openedFromChart: chart, sourcePlatform: platform)
                #if os(iOS)
                case .queuePlaylist(let target, let id, let platform, _):
                    QueuePlaylistPage(target: target, trackID: id, platform: platform)
                case .createdPlaylist(let id):
                    PlaylistDetailView(playlistID: id)
                case .createdQQPlaylist(let playlist):
                    QQPlaylistDetailView(playlist: playlist)
                case .otherCreatedPlaylist(let entry):
                    PlaylistDetailView(playlistID: entry.playlist.id, sourcePlatform: entry.platform, otherOwner: entry)
                        .id(entry.id)
                case .createdQQSavedPlaylist(let row):
                    QQSavedPlaylistView(dissid: row.playlist.id, title: row.playlist.name,
                                        accountUin: row.accountID,
                                        credentials: QQMusicAuth.shared.savedPlaybackAccounts().first { $0.id == row.accountID }?.credentials ?? [:],
                                        coverURL: row.playlist.coverURL, accountName: row.accountName, dirid: row.playlist.dirid)
                #endif
                case .chartPlaylist(let id):
                    PlaylistDetailView(playlistID: id, openedFromChart: true)
                case .radarPlaylist(let id):
                    PlaylistDetailView(playlistID: id, recommendationContext: .radar)
                case .qqTrackAlbum(let album):
                    QQAlbumDetailView(album: album)
                case .qqTrackArtist(let artist):
                    TrackQQArtistPage(ref: artist)
                case .album(let id):
                    AlbumDetailView(albumID: id)
                case .artist(let id):
                    ArtistDetailView(artistID: id)
                case .daily:
                    DailySongsView()
                case .localPlaylists:
                    LocalPlaylistsListView()
                case .localPlaylist(let id):
                    LocalPlaylistDetailView(playlistID: id)
                case .allPlatformLiked:
                    AllPlatformLikedView()
                case .recommendationSongs(let platform, let roaming):
                    DailySongsView(platform: platform, roaming: roaming)
                case .toplists:
                    ToplistsView()
                case .recents:
                    RecentsView()
                case .collections:
                    CollectionsView()
                case .cloud:
                    CloudView()
                case .search(let query):
                    SearchView(query: query)
                case .listeningRank:
                    ListeningRankView()
                case .messages:
                    MessagesView()
                case .conversation(let userID, let nickname, let ownerID):
                    ConversationView(userID: userID, nickname: nickname, ownerID: ownerID)
                }
            }
            .playerContentInset()
            #if os(macOS)
            // The main window draws navigation beside the detail title
            // (`PageNavigationBand`), keeping the sidebar toggle fixed.
            .navigationBarBackButtonHidden(true)
            #endif
        }
    }
}

extension View {
    func playerChrome(geometry: MainColumnGeometry) -> some View {
        modifier(PlayerChromeModifier(geometry: geometry))
    }

    /// Pages clear the floating player bar with an explicit trailing
    /// `PlayerClearanceSpacer` in their scroll content; safeAreaPadding
    /// proved unreliable inside navigation stacks (#12).
    func playerContentInset() -> some View {
        self
    }

    func appDestinations() -> some View {
        modifier(DestinationsModifier())
    }
}

/// Trailing spacer for scrollable pages so the last row clears the
/// floating player bar.
struct PlayerClearanceSpacer: View {
    @EnvironmentObject private var player: PlayerService
    #if os(iOS)
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.floatingChromeClearance) private var floatingChromeClearance
    #endif

    var body: some View {
        #if os(iOS)
        if let floatingChromeClearance {
            Color.clear.frame(height: floatingChromeClearance)
        } else if settings.onlyLibrarySection {
            Color.clear.frame(height: player.miniPlayerTrack != nil
                ? Theme.Layout.FloatingChrome.miniPlayerHeight
                    + Theme.Layout.FloatingChrome.bottomMargin
                    + Theme.Layout.FloatingChrome.extraPadding
                : Theme.Layout.scrollBreathingMargin)
        } else if #available(iOS 26.0, *) {
            // On iOS 26+, the native TabView bottom accessory automatically
            // expands the content safe area insets; keep only the breathing margin.
            Color.clear.frame(height: Theme.Layout.scrollBreathingMargin)
        } else {
            // On iOS < 26, customTabInterface floats above content and requires
            // explicit bottom clearance.
            Color.clear.frame(
                height: player.miniPlayerTrack != nil
                    ? Theme.Layout.FloatingChrome.fullChromeClearance
                    : Theme.Layout.FloatingChrome.tabBarClearance
            )
        }
        #else
        Color.clear.frame(
            height: Theme.Layout.playerChromeClearance + Theme.Layout.scrollBreathingMargin
        )
        #endif
    }
}

extension Track {
    // Older QQ track snapshots retained the album MID only in the artwork URL.
    var qqAlbumMID: String? {
        if let mid = album.qqMid, !mid.isEmpty { return mid }
        let prefix = "T002R300x300M000"
        guard let url = URL(string: album.picUrl ?? ""), url.host == "y.gtimg.cn",
              url.lastPathComponent.hasPrefix(prefix) else { return nil }
        let mid = String(url.deletingPathExtension().lastPathComponent.dropFirst(prefix.count))
        return mid.isEmpty ? nil : mid
    }

    @MainActor var albumDestination: Destination {
        if let mid = qqAlbumMID {
            return .qqTrackAlbum(.init(id: String(album.id), mid: mid, name: album.name,
                                      artistName: artists.map { $0.name }.joined(separator: " / "),
                                      coverURL: album.picUrl ?? ""))
        }
        ExtraPlatformRouter.shared.restore(self)
        return .album(album.id)
    }

    @MainActor func artistDestination(_ artist: ArtistRef) -> Destination {
        if artist.qqMid != nil || qqAlbumMID != nil { return .qqTrackArtist(artist) }
        ExtraPlatformRouter.shared.restore(self)
        return .artist(artist.id)
    }
}

private struct TrackQQArtistPage: View {
    let ref: ArtistRef
    @State private var resolved: QQMusicAuth.ArtistSummary?
    @State private var failed = false

    init(ref: ArtistRef) {
        self.ref = ref
        if let mid = ref.qqMid, !mid.isEmpty {
            _resolved = State(initialValue: .init(id: String(ref.id), mid: mid, name: ref.name, coverURL: ""))
        } else {
            _resolved = State(initialValue: nil)
        }
    }

    var body: some View {
        Group {
            if let resolved { QQArtistDetailView(artist: resolved) }
            else if failed { Text("未找到对应的 QQ 音乐歌手") }
            else { ProgressView() }
        }.task(id: ref) {
            if let mid = ref.qqMid, !mid.isEmpty {
                resolved = .init(id: String(ref.id), mid: mid, name: ref.name, coverURL: "")
                failed = false
            } else {
                let results = await QQMusicAuth.shared.searchArtists(query: ref.name)
                guard !Task.isCancelled else { return }
                resolved = results.first { ref.id > 0 && $0.id == String(ref.id) }
                    ?? results.first { $0.name == ref.name && !$0.mid.isEmpty }
                failed = resolved == nil
            }
        }
    }
}
