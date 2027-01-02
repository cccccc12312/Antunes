import Combine
import SwiftUI

enum TrackRowStyle {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact

    var desktopRowHeight: CGFloat { self == .albumTrack ? 46 : 52 }
}

enum RecommendationContext {
    case daily
    case radar
}

// MARK: - Row

@MainActor
private final class ListPlaybackState {
    static let shared = ListPlaybackState()

    final class Row: ObservableObject {
        @Published var isCurrent: Bool
        init(isCurrent: Bool) { self.isCurrent = isCurrent }
    }

    // A transition affects only the previous and next IDs. Repeated appearances
    // of a track share a flag, and the index does not retain offscreen rows.
    private let rows = NSMapTable<NSNumber, Row>.strongToWeakObjects()
    private var currentID: Int?
    private var subscription: AnyCancellable?

    func row(for id: Int) -> Row {
        let key = NSNumber(value: id)
        if let row = rows.object(forKey: key) { return row }
        let row = Row(isCurrent: currentID == id)
        rows.setObject(row, forKey: key)
        return row
    }

    private init() {
        #if os(iOS)
        let tracks = DualPlayback.shared.$focused.map { $0.$currentTrack }.switchToLatest()
        #else
        let tracks = PlayerService.shared.$currentTrack
        #endif
        subscription = tracks.map { $0?.id }.removeDuplicates().sink { [weak self] id in
            guard let self else { return }
            let previous = currentID
            currentID = id
            if let previous { rows.object(forKey: NSNumber(value: previous))?.isCurrent = false }
            if let id { rows.object(forKey: NSNumber(value: id))?.isCurrent = true }
        }
    }
}

// Only the current row needs transport and full-player visibility changes.
private struct CurrentTrackIndicator: View {
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        PlayingIndicator(animating: player.isPlaying && !player.showNowPlaying)
    }
}

struct TrackRow: View {
    let track: Track
    let index: Int
    var style: TrackRowStyle = .full
    var showRank: Bool = false
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReplaced: ((Track) -> Void)?
    let onPlay: () -> Void
    private let keepArtworkWhileRefreshing: Bool

    @ObservedObject private var playback: ListPlaybackState.Row
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .body) private var compactArtworkSize: CGFloat = 48
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = 64
    @ScaledMetric(relativeTo: .body) private var compactAlbumRowHeight: CGFloat = 50
    // Native cells retain this view graph when rebound to another song. Scope
    // transient state and asynchronous completions to the song they belong to.
    @State private var hoveredTrackID: Int?
    /// Only this track's download state, so another row's transfer cannot
    /// re-evaluate this body four times a second.
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, index: Int, style: TrackRowStyle = .full, showRank: Bool = false, playability: TrackPlayability = .playable,
         trailingText: String? = nil, removableFromPlaylistID: Int? = nil, onRemoved: (() -> Void)? = nil,
         onRecommendationReplaced: ((Track) -> Void)? = nil, keepArtworkWhileRefreshing: Bool = false,
         onPlay: @escaping () -> Void) {
        self.track = track
        self.index = index
        self.style = style
        self.showRank = showRank
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onRecommendationReplaced = onRecommendationReplaced
        self.onPlay = onPlay
        self.keepArtworkWhileRefreshing = keepArtworkWhileRefreshing
        _playback = ObservedObject(wrappedValue: ListPlaybackState.shared.row(for: track.id))
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var isCurrent: Bool { playback.isCurrent }
    private var isHovering: Bool { hoveredTrackID == track.id }
    private var isOffline: Bool { downloadState.isOffline }
    private var isPlayable: Bool { playability == .playable || isOffline }
    private var needsNetwork: Bool { downloadState.needsNetwork }
    private var showsArtwork: Bool { style != .albumTrack }

    private var hidesLeadingIndex: Bool {
        #if os(iOS)
        return isCompact && showsArtwork && !showRank
        #else
        return false
        #endif
    }

    private var isCompact: Bool {
        #if os(iOS)
        return LayoutSizeClass.isCompact(horizontal: horizontalSizeClass, vertical: verticalSizeClass,
                                         fallback: UIDevice.current.userInterfaceIdiom == .phone)
        #else
        return false
        #endif
    }

    var body: some View {
        HStack(spacing: 12) {
            if !hidesLeadingIndex {
                leadingIndicator
            }

            if showsArtwork {
                artwork
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(track.name)
                        .font(isCompact ? .callout.weight(.medium) : .system(size: 13, weight: .medium))
                        .foregroundStyle(isCurrent ? Theme.accent : .primary)
                        .lineLimit(1)
                    if let subtitle = track.subtitle, !isCompact {
                        Text("(\(subtitle))")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    if track.fee == 1 {
                        VIPBadge()
                    }
                }
                artistLinks
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                if track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty {
                    Button {
                        openDestination(track.albumDestination)
                    } label: {
                        Text(track.album.name)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑：\(track.album.name)")
                    .frame(maxWidth: 220, alignment: .leading)
                } else {
                    Text(track.album.name)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if let reason = playability.reason, !isOffline {
                Text(reason)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }

            if let trailingText {
                Text(trailingText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            likeAndDuration
                .padding(.leading, isCompact ? 12 : 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isCompact ? 6 : 5)
        // Keep the row and its virtual scroll extent in agreement (#3).
        .frame(height: rowHeight)
        .opacity(isPlayable && !needsNetwork ? 1 : 0.45)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(isHovering ? Color.primary.opacity(0.06) : .clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            // Scrolling moves many rows beneath the pointer. Avoid starting a
            // new implicit animation for every row crossed during a scroll.
            hoveredTrackID = hovering ? track.id : nil
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            playSelectedTrack()
        }
        #else
        .onTapGesture {
            playSelectedTrack()
        }
        #endif
        .modifier(TrackContextMenu(track: track, removableFromPlaylistID: removableFromPlaylistID,
                                   onRemoved: onRemoved, onRecommendationReplaced: onRecommendationReplaced,
                                   onPlay: onPlay))
        .onChange(of: track.id) { _ in hoveredTrackID = nil }
    }

    private func playSelectedTrack() {
        if isPlayable || needsNetwork { AppTouchFeedback.perform() }
        if needsNetwork { ToastCenter.shared.show(String(localized: "此歌曲需要联网播放", bundle: AppLanguage.bundle)) }
        else if isPlayable { onPlay() }
    }

    @ViewBuilder
    private var artwork: some View {
        #if os(iOS)
        Button(action: onPlay) {
            artworkImage
        }
        .buttonStyle(.plain)
        .disabled(!isPlayable)
        .accessibilityLabel("播放：\(track.name)")
        #else
        if track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty {
            Button {
                openDestination(track.albumDestination)
            } label: {
                artworkImage
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        } else {
            artworkImage
        }
        #endif
    }

    @ViewBuilder
    private var artworkImage: some View {
        if isCompact {
            trackThumbnail(size: 160)
                .frame(width: compactArtworkSize, height: compactArtworkSize)
                .overlay(alignment: .bottomTrailing) {
                    if hidesLeadingIndex, isCurrent {
                        CurrentTrackIndicator()
                            .padding(5)
                            .appMaterial(
                                .ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .padding(4)
                    }
                }
                .compositingGroup()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        } else {
            trackThumbnail(size: 96)
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        }
    }

    @ViewBuilder
    private func trackThumbnail(size: Int) -> some View {
        let url = track.album.picUrl?.resizedImageURL(size)
        #if os(iOS)
        let owner = keepArtworkWhileRefreshing && track.album.id > 0
            ? CachedImageState.Owner(trackID: track.id, albumID: track.album.id) : nil
        CachedAsyncImage(url: url, animated: false, owner: owner) {
            Rectangle().fill(.quaternary.opacity(0.5))
        }
        #else
        CachedAsyncImage(url: url, animated: false)
        #endif
    }

    @ViewBuilder
    private var artistLinks: some View {
        #if os(iOS)
        Text(track.artistNames)
            .font(isCompact ? .footnote : .system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        #else
        let artists = track.artists.filter { ($0.id > 0 || $0.qqMid?.isEmpty == false) && !$0.name.isEmpty }
        if artists.isEmpty {
            Text(track.artistNames)
                .font(isCompact ? .footnote : .system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            HStack(spacing: 0) {
                ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                    if index > 0 {
                        Text(" / ")
                    }
                    Button {
                        openDestination(track.artistDestination(artist))
                    } label: {
                        Text(artist.name)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
            }
            .font(isCompact ? .footnote : .system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        #endif
    }

    private var rowHeight: CGFloat {
        if style == .albumTrack {
            return isCompact ? compactAlbumRowHeight : style.desktopRowHeight
        }
        return isCompact ? compactRowHeight : style.desktopRowHeight
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        ZStack {
            if isCurrent {
                CurrentTrackIndicator()
            } else if isHovering, isPlayable {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else if showRank {
                Text(String(index))
                    .font(.system(size: index <= 3 ? 14 : 13, weight: index <= 3 ? .bold : .semibold).monospacedDigit())
                    .foregroundStyle(index <= 3 ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            } else {
                Text(String(index))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 28)
    }

    private var likeAndDuration: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            // A saved track already keeps the button visible through its own state.
            TrackDownloadButton(track: track, isVisible: isHovering)
                // Keep download confirmation and in-flight button state bound
                // to their original song without replacing the whole row.
                .id(track.id)
            #else
            TrackDownloadButton(track: track, isVisible: false)
            #endif
            let liked = account.isLiked(track)
            FavoriteAccountButton(track: track) {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .font(.system(size: 12))
                    .foregroundStyle(liked ? AnyShapeStyle(Color(red: 1.0, green: 77 / 255, blue: 109 / 255)) : AnyShapeStyle(.secondary))
                    .contentShape(Rectangle())
            }
            .opacity(liked || isHovering ? 1 : 0)

            #if os(iOS)
            if downloadState.isDownloaded {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("已下载")
            }
            #endif
            Text(Formatters.duration(track.duration))
                .font(.system(size: 11.5).monospacedDigit())
                #if os(iOS)
                .foregroundStyle(downloadState.isDownloaded && downloadState.status == nil
                    ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(.tertiary))
                #else
                .foregroundStyle(.tertiary)
                #endif
                .frame(width: 36, alignment: .trailing)
        }
    }
}

struct SavedRemoval: Identifiable {
    let platform: MusicPlatform
    let accountID: String
    let accountName: String
    let playlistName: String
    var playlistID: String? = nil
    var dirid = 0
    let track: Track
    var didRemove: @MainActor () async -> Void = {}

    var id: String { "\(platform.rawValue):\(accountID):\(playlistID ?? "liked")" }
    var label: String { "\(platform.displayName) · \(accountName) · \(playlistName)" }

    @MainActor func perform() async throws {
        if let playlistID {
            try await OtherAccountPlaylistsModel.removeTracks(platform: platform, accountID: accountID,
                playlistID: playlistID, dirid: dirid, tracks: [track])
        } else {
            try await OtherAccountPlaylistsModel.removeFavorite(track: track, platform: platform, accountID: accountID)
        }
        await didRemove()
    }
}

private struct LocalRemovalKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    @Entry var editPlaylistTracks: (() -> Void)? = nil

    fileprivate var removeLocalEntry: (() -> Void)? {
        get { self[LocalRemovalKey.self] }
        set { self[LocalRemovalKey.self] = newValue }
    }
}

private struct SavedRemovalsKey: EnvironmentKey {
    static let defaultValue: @MainActor (Track) -> [SavedRemoval] = { _ in [] }
}

extension EnvironmentValues {
    var savedRemovals: @MainActor (Track) -> [SavedRemoval] {
        get { self[SavedRemovalsKey.self] }
        set { self[SavedRemovalsKey.self] = newValue }
    }
}

private struct PlayerGlassMenuKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var insidePlayerGlassMenu: Bool {
        get { self[PlayerGlassMenuKey.self] }
        set { self[PlayerGlassMenuKey.self] = newValue }
    }
}

/// 播放页的更多按钮保持轻点触发，使用与单曲长按菜单相同的面板。
struct PlayerMoreMenu<Actions: View, Trigger: View>: View {
    let title: String
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let label: () -> Trigger

    var body: some View {
        #if os(iOS)
        label().modifier(GlassContextMenu(title: title, enabled: true, songMenu: true,
                                          opensOnTap: true, actions: actions))
        #else
        Menu(content: actions, label: label)
        #endif
    }
}

/// 在磨砂面板内原地展开，其他位置仍使用系统子菜单。
struct PlayerSubmenu<Actions: View, Trigger: View>: View {
    @Environment(\.insidePlayerGlassMenu) private var inline
    @State private var expanded = false
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let label: () -> Trigger

    var body: some View {
        if inline {
            Button { expanded.toggle() } label: {
                HStack {
                    label()
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 2) { actions() }
                    .padding(.leading, 12)
            }
        } else {
            Menu(content: actions, label: label)
        }
    }
}

#if os(iOS)
/// Keep the original action closures. Presenting a picker or alert must wait
/// until the action sheet has actually left the presentation stack.
struct GlassMenuButtonStyle: PrimitiveButtonStyle {
    let select: (@escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            select { configuration.trigger() }
        } label: {
            configuration.label
                .font(.body)
                .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct GlassContextMenu<Actions: View>: ViewModifier {
    let title: String
    let enabled: Bool
    let songMenu: Bool
    var opensOnTap = false
    let actions: () -> Actions
    @AppStorage("customGlass") private var customGlass = false
    @State private var showing = false
    @State private var pending: (() -> Void)?
    @State private var menuHeight: CGFloat = 320

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if customGlass {
            let trigger = menuTrigger(content)
            if #available(iOS 18.0, *) {
                // 使用独立透明容器并清除系统 dimming 层，仅弹出操作列表本身，上方与周围不留黑色遮罩。
                trigger.fullScreenCover(isPresented: $showing, onDismiss: finishMenu) {
                    GeometryReader { geometry in
                        ZStack(alignment: .bottom) {
                            Color.clear
                                .contentShape(Rectangle())
                                .ignoresSafeArea()
                                .onTapGesture { showing = false }
                                .accessibilityHidden(true)
                            panel
                                .frame(maxWidth: 560)
                                .frame(height: max(0, min(expanded ? geometry.size.height : menuHeight,
                                                         geometry.size.height - 24)))
                                .background {
                                    AnyuGlassSurface(shape: RoundedRectangle(cornerRadius: 28, style: .continuous),
                                                     minimumStrength: songMenu ? 0.82 : 0.72)
                                }
                                .padding(12)
                                .accessibilityAction(.escape) { showing = false }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                    .background(ClearPresentationBackdrop())
                    .presentationBackground(.clear)
                }
            } else {
                trigger.sheet(isPresented: $showing, onDismiss: finishMenu) {
                    Group {
                        if songMenu {
                            panel.modifier(ReadableGlassSheet())
                        } else if #available(iOS 16.4, *) {
                            standardPanel.presentationBackground(.clear)
                        } else {
                            standardPanel
                        }
                    }
                    .presentationDetents([.height(menuHeight), .large])
                    .presentationDragIndicator(.hidden)
                    .modifier(UndimmedSheetBackdrop())
                }
            }
        } else if opensOnTap {
            Menu(content: actions) { content }
        } else {
            content.contextMenu(menuItems: actions)
        }
    }

    @ViewBuilder private func menuTrigger(_ content: Content) -> some View {
        if opensOnTap {
            Button(action: presentMenu) { content }
        } else {
            content
                .onLongPressGesture(perform: presentMenu)
                .accessibilityAction(named: Text("更多操作"), presentMenu)
        }
    }

    private func presentMenu() {
        AppTouchFeedback.perform()
        showing = true
    }

    @State private var expanded = false

    private func finishMenu() {
        expanded = false
        let action = pending
        pending = nil
        action?()
    }

    private var standardPanel: some View {
        panel
            .background { AnyuGlassSurface(shape: RoundedRectangle(cornerRadius: 28, style: .continuous)) }
            .padding(8)
    }

    private var panel: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showing = false } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold))
                        .frame(width: 40, height: 40).contentShape(Circle())
                        .background { AnyuGlassSurface(shape: Circle()) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.leading, 14)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
                guard #available(iOS 26.0, *), songMenu else { return }
                let dy = value.translation.height
                guard abs(dy) > max(44, abs(value.translation.width)) else { return }
                if dy > 0 && !expanded { showing = false }
                else { withAnimation(.easeOut(duration: 0.2)) { expanded = dy < 0 } }
            })
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    actions()
                }
                .environment(\.insidePlayerGlassMenu, opensOnTap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    // Header, divider and insets occupy 96pt. Long lists scroll.
                    menuHeight = min(510, max(150, height + 96))
                }
                .buttonStyle(GlassMenuButtonStyle { action in
                    guard pending == nil else { return }
                    AppTouchFeedback.perform()
                    pending = action
                    showing = false
                })
            }
        }
        .padding(12)
    }
}
#endif

extension View {
    @ViewBuilder func appContextMenu<Actions: View>(_ title: String, enabled: Bool = true, songMenu: Bool = false,
                                                   @ViewBuilder actions: @escaping () -> Actions) -> some View {
        #if os(iOS)
        modifier(GlassContextMenu(title: title, enabled: enabled, songMenu: songMenu, actions: actions))
        #else
        if enabled { contextMenu(menuItems: actions) } else { self }
        #endif
    }
}

/// 推荐横排里的播放按钮会与长按竞争。iOS 和普通歌曲行一样单独识别轻点。
struct RecommendationTrackCard<Label: View>: View {
    let track: Track
    let play: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Group {
            #if os(iOS)
            label()
                .contentShape(Rectangle())
                .onTapGesture(perform: play)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { play() }
            #else
            Button(action: play, label: label).buttonStyle(.plain)
            #endif
        }
        .modifier(TrackContextMenu(track: track, onPlay: play))
    }
}

struct PlaylistSelectionBar<ID: Hashable>: View {
    @Binding var isSelecting: Bool
    @Binding var selectedIDs: Set<ID>
    let selectedTrackList: () -> [Track]
    let toggleSelectAll: () -> Void
    let downloadSelection: () -> Void
    let likeSelection: () -> Void
    var deleteSelection: (() -> Void)? = nil
    @State private var addSelectionToPlaylist = false
    @State private var confirmDelete = false

    private func selectionAction(_ symbol: String, _ label: String,
                                 enabled: Bool = true,
                                 destructive: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .foregroundStyle(destructive && enabled ? Color.red : Color.primary)
                .frame(width: 38, height: 38)
                .background(.primary.opacity(0.06), in: Circle())
                .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("playlist-select-\(label)")
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("已选 \(selectedIDs.count) 首")
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .accessibilityIdentifier("playlist-select-count")
            Spacer(minLength: 0)
            selectionAction("checkmark.circle", "全选") { toggleSelectAll() }
            selectionAction("arrow.down.circle", "下载所选", enabled: !selectedIDs.isEmpty) { downloadSelection() }
            selectionAction("heart", "收藏所选", enabled: !selectedIDs.isEmpty) { likeSelection() }
            selectionAction("text.badge.plus", "添加到歌单", enabled: !selectedIDs.isEmpty) {
                addSelectionToPlaylist = true
            }
            if deleteSelection != nil {
                selectionAction("trash", "删除所选", enabled: !selectedIDs.isEmpty, destructive: true) {
                    confirmDelete = true
                }
            }
            Button("完成") {
                withAnimation(AppAnimation.standard) {
                    isSelecting = false
                    selectedIDs = []
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .accessibilityIdentifier("playlist-select-done")
        }
        .padding(.vertical, 2)
        .addToPlaylistPicker(isPresented: $addSelectionToPlaylist) {
            AddToPlaylistSheet(tracks: selectedTrackList())
        }
        .confirmationDialog(
            "确定从歌单中删除所选的 \(selectedIDs.count) 首歌曲？",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                deleteSelection?()
            }
            Button("取消", role: .cancel) {}
        }
    }
}

struct TrackContextMenu: ViewModifier {
    #if os(iOS)
    @AppStorage("customGlass") private var customGlass = false
    #else
    private let customGlass = false
    #endif
    @Environment(\.removeLocalEntry) private var removeLocalEntry
    @Environment(\.savedRemovals) private var savedRemovals
    @State private var pendingRemoval: SavedRemoval?
    @State private var removing = false
    let track: Track
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReplaced: ((Track) -> Void)?
    let onPlay: () -> Void

    private var player: PlayerService { PlayerService.shared }
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @State private var addToPlaylistTrack: Track?
    @Environment(\.editPlaylistTracks) private var editPlaylistTracks
    @State private var replacingRecommendationIDs: Set<Int> = []

    private var isReplacingRecommendation: Bool { replacingRecommendationIDs.contains(track.id) }

    func body(content: Content) -> some View {
        content
            .appContextMenu(track.name, songMenu: true) { contextMenuItems }
            .alert(item: $pendingRemoval) { target in
                Alert(title: Text("确认移除歌曲？"),
                      message: Text("将《\(target.track.name)》从「\(target.label)」移除，保留本地下载。"),
                      primaryButton: .destructive(Text("移除")) {
                          guard !removing else { return }
                          removing = true
                          Task { @MainActor in
                              defer { removing = false }
                              do {
                                  try await target.perform()
                                  ToastCenter.shared.show("已移除歌曲")
                              } catch { ToastCenter.shared.show(error.localizedDescription) }
                          }
                      }, secondaryButton: .cancel())
            }
            .addToPlaylistPicker(item: $addToPlaylistTrack) { selectedTrack in
                AddToPlaylistSheet(track: selectedTrack)
            }
            .onChange(of: track.id) { _ in
                addToPlaylistTrack = nil
            }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button("播放") { onPlay() }
        #if os(iOS)
        if DualPlayback.shared.enabled {
            Button("使用主播放器播放") { DualPlayback.shared.play(on: DualPlayback.shared.main, action: onPlay) }
            Button("使用副播放器播放") { DualPlayback.shared.play(on: DualPlayback.shared.auxiliary, action: onPlay) }
        }
        #endif
        TrackDownloadActions(track: track)
        Button("下一首播放") {
            player.addToPlayNext(track)
        }
        #if os(iOS)
        Button("相似风格漫游") { player.startSimilarStyleRadio(seed: track) }
        #endif
        Divider()
        let targets = savedRemovals(track)
        if !targets.contains(where: { $0.playlistID == nil }) {
            let liked = account.isLiked(track)
            Button(liked ? String(localized: "从「我喜欢」中移除", bundle: AppLanguage.bundle) : String(localized: "添加到「我喜欢」", bundle: AppLanguage.bundle)) {
                Task { await account.toggleLike(track: track) }
            }
        }
        ForEach(targets) { target in
            Button("从「\(target.label)」移除", role: .destructive) { pendingRemoval = target }
                .disabled(removing)
        }
        Button("收藏到歌单…") {
            addToPlaylistTrack = track
        }
        if let editPlaylistTracks {
            Button("编辑歌单", action: editPlaylistTracks)
        }
        if let removeLocalEntry {
            Button("从歌单中删除", role: .destructive, action: removeLocalEntry)
        } else if let pid = removableFromPlaylistID {
            Button("从歌单中删除", role: .destructive) {
                Task {
                    do {
                        try await MusicAPI.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除", bundle: AppLanguage.bundle))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
        }
        if !account.isLiked(track), let onRecommendationReplaced {
            Button(String(localized: "不感兴趣", bundle: AppLanguage.bundle)) {
                guard !isReplacingRecommendation else { return }
                let trackID = track.id
                replacingRecommendationIDs.insert(trackID)
                Task {
                    defer { replacingRecommendationIDs.remove(trackID) }
                    do {
                        let replacement = try await MusicAPI.dislikeRecommendedSong(id: track.id)
                        onRecommendationReplaced(replacement)
                        ToastCenter.shared.show(String(localized: "已减少推荐", bundle: AppLanguage.bundle))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            .disabled(isReplacingRecommendation)
        }
        Divider()
        if track.album.id > 0 || track.qqAlbumMID != nil {
            Button("查看专辑") {
                openDestination(track.albumDestination)
            }
        }
        let artists = track.artists.filter { ($0.id > 0 || $0.qqMid?.isEmpty == false) && !$0.name.isEmpty }
        if artists.count == 1, let artist = artists.first {
            Button("查看歌手：\(artist.name)") {
                openDestination(track.artistDestination(artist))
            }
        } else if artists.count > 1 {
            TrackArtistsMenu(track: track, artists: artists, inGlassMenu: customGlass, openDestination: openDestination)
        }
    }
}

private struct TrackArtistsMenu: View {
    let track: Track
    let artists: [ArtistRef]
    var inGlassMenu = false
    let openDestination: (Destination) -> Void
    @State private var expanded = false

    @ViewBuilder private var items: some View {
        ForEach(Array(artists.enumerated()), id: \.offset) { _, artist in
            Button {
                openDestination(track.artistDestination(artist))
            } label: {
                Label(artist.name, systemImage: "person")
            }
        }
    }

    var body: some View {
        if inGlassMenu {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Text("查看歌手")
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded { items.padding(.leading, 12) }
        } else {
            Menu("查看歌手") { items }
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool

    var body: some View {
        SpectrumBars(animating: animating)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView() }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            animating ? start() : stop()
        }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        #endif
        buildBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit { timer?.invalidate() }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars() {
        guard let host = hostLayer else { return }
        let color = PlatformColor(Theme.accent).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        startedAt = CACurrentMediaTime()
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold still through that rather than animating,
            // which reads as a glitch right as a song starts.
            live = spectrum.isLive
            guard live else {
                apply(scaleForAll: Self.minHeight / Self.maxHeight)
                return
            }
        case .untappable:
            live = false
        case .idle, .preparing:
            // Not yet known whether this source can be tapped.
            apply(scaleForAll: Self.minHeight / Self.maxHeight)
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    private func apply(scaleForAll scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

struct QueuePlaylistLocator {
    let trackID: Int
    let platform: MusicPlatform?
    let scroll: @MainActor (String?) -> Void
}

private struct QueuePlaylistLocatorKey: EnvironmentKey {
    static let defaultValue: QueuePlaylistLocator? = nil
}

extension EnvironmentValues {
    var queuePlaylistLocator: QueuePlaylistLocator? {
        get { self[QueuePlaylistLocatorKey.self] }
        set { self[QueuePlaylistLocatorKey.self] = newValue }
    }
}

struct TrackListView: View {
    enum Layout {
        case stack
        #if os(macOS)
        /// One reusable native table cell, retaining the complete playback queue.
        case singleRow(Int)
        #endif
    }

    private let rowSpacing: CGFloat = 1

    let tracks: [Track]
    var style: TrackRowStyle = .full
    var showRank: Bool = false
    var privileges: [Int: TrackPrivilege] = [:]
    var source: PlaySource = .none
    var origin: QueuePlaylistOrigin?
    @Environment(\.queuePlaylistLocator) private var queueLocator
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    var recommendationContext: RecommendationContext?
    var onRecommendationReplaced: ((Track, Track) -> Void)?
    var selection: Binding<Set<Int>>?
    var onMove: ((Int, Int, Bool) -> Void)?
    @State private var reorderToken = UUID().uuidString
    @State private var dropTarget: Int?
    var layout: Layout = .stack
    /// What a row tap plays, starting at that row; defaults to `tracks`. A
    /// search shows a subset but passes the whole list, so a result plays in
    /// its place in the playlist rather than as a queue of matches.
    var queue: [Track]?
    /// 每首歌的磁盘占用文字（如「12.0 MB」），用于「已下载」列表。
    var sizeLabels: [Int: String] = [:]
    var localSelection: Binding<Set<String>>?
    var localEntries: [LocalPlaylistEntry]?
    var onLocalRemoval: ((LocalPlaylistEntry) -> Void)?

    // Playback state belongs to TrackRow; the list only starts playback.
    private var player: PlayerService { PlayerService.shared }
    @EnvironmentObject private var account: AccountStore

    @ViewBuilder
    var body: some View {
        switch layout {
        case .stack:
            LazyVStack(spacing: rowSpacing) {
                if let localEntries, let onLocalRemoval {
                    // 平台间数字 ID 可能重复，搜索结果也必须使用原始条目标识。
                    let rows = localEntries.indices.lazy.map { (index: $0, id: localEntries[$0].id) }
                    ForEach(rows, id: \.id) { index, _ in
                        row(at: index).environment(\.removeLocalEntry, { onLocalRemoval(localEntries[index]) })
                    }
                } else {
                    rows(in: tracks.indices)
                }
            }
            // 异步加载和分页都可能晚于页面出现。目标行就绪后只定位一次。
            .task(id: queueMatch) {
                guard let queueLocator, let index = queueMatch else { return }
                let entryID = localEntries?[index].id
                await Task.yield()
                guard !Task.isCancelled else { return }
                queueLocator.scroll(entryID)
            }
        #if os(macOS)
        case .singleRow(let index):
            // The native table already provides one reusable cell. A keyed
            // ForEach here would discard the entire row graph on every reuse.
            row(at: index)
        #endif
        }
    }

    private var queueMatch: Int? {
        guard let queueLocator, origin != nil else { return nil }
        return tracks.indices.first { index in
            let track = tracks[index]
            guard track.id == queueLocator.trackID else { return false }
            guard let platform = queueLocator.platform else { return true }
            return (localEntries?[index].originPlatform ?? CrossPlatformTrackMatcher.originPlatform(for: track)) == platform
        }
    }

    private func rows(in range: Range<Int>) -> some View {
        // Keep stable song IDs without materializing a copy of every Track.
        let rows = range.lazy.map { [tracks] in (index: $0, id: tracks[$0].id) }
        return ForEach(rows, id: \.id) { index, id in
            row(at: index)
                .id(id)
        }
    }

    private var isPlaylistSource: Bool {
        if case .playlist = source { return true }
        return false
    }

    private func row(at index: Int) -> some View {
        let track = tracks[index]
        let recommendationHandler = onRecommendationReplaced
        let row = TrackRow(
            track: track,
            index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
            style: style,
            showRank: showRank,
            playability: playability(of: track),
            trailingText: sizeLabels[track.id],
            removableFromPlaylistID: removableFromPlaylistID,
            onRemoved: { onRemoved?(track) },
            onRecommendationReplaced: recommendationContext == nil || recommendationHandler == nil
                ? nil
                : { replacement in recommendationHandler?(track, replacement) },
            keepArtworkWhileRefreshing: isPlaylistSource
        ) {
            player.play(tracks: playableTracks, source: source, origin: origin, startAt: track,
                        context: context)
        }
        return VStack(spacing: 0) {
            if selection != nil || localSelection != nil {
                let entryID = localEntries?[index].id
                let selected = entryID.map { localSelection?.wrappedValue.contains($0) == true }
                    ?? (selection?.wrappedValue.contains(track.id) == true)
                let selectable = Button {
                    if let entryID, let localSelection {
                        if selected { localSelection.wrappedValue.remove(entryID) }
                        else { localSelection.wrappedValue.insert(entryID) }
                    } else if let selection {
                        if selected { selection.wrappedValue.remove(track.id) }
                        else { selection.wrappedValue.insert(track.id) }
                    }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? Theme.accent : Color.secondary)
                            .frame(width: 32)
                        row.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                    .background(Theme.accent.opacity(selected ? 0.07 : 0), in: RoundedRectangle(cornerRadius: Theme.Radius.standard))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(track.name), \(track.artistNames)"))
                .accessibilityValue(selected ? Text("已选择") : Text("未选择"))
                .accessibilityIdentifier("select-download-\(track.id)")
                #if os(iOS)
                if let onMove {
                    reorderTarget(HStack(spacing: 0) {
                        selectable
                        reorderHandle(track, at: index, move: onMove)
                    }, track: track, move: onMove)
                } else { selectable }
                #else
                selectable
                #endif
            } else { row }
        }
    }

    #if os(iOS)
    private func reorderHandle(_ track: Track, at index: Int, move: @escaping (Int, Int, Bool) -> Void) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .draggable("\(reorderToken):\(track.id)")
            .accessibilityLabel("调整\(track.name)的顺序")
            .accessibilityAdjustableAction { direction in
                let offset = direction == .increment ? 1 : -1
                if tracks.indices.contains(index + offset) {
                    move(track.id, tracks[index + offset].id, offset > 0)
                }
            }
    }

    private func reorderTarget<Row: View>(_ row: Row, track: Track, move: @escaping (Int, Int, Bool) -> Void) -> some View {
        row.background(alignment: .center) {
            if dropTarget == track.id { Theme.accent.opacity(0.12) }
        }
        .dropDestination(for: String.self) { strings, _ in
            guard let token = strings.first, token.hasPrefix(reorderToken + ":"),
                  let id = Int(token.dropFirst(reorderToken.count + 1)), id != track.id,
                  let from = tracks.firstIndex(where: { $0.id == id }),
                  let to = tracks.firstIndex(where: { $0.id == track.id }) else { return false }
            move(id, track.id, to > from)
            return true
        } isTargeted: { inside in
            if inside { dropTarget = track.id }
            else if dropTarget == track.id { dropTarget = nil }
        }
    }
    #endif

    private var playableTracks: [Track] {
        (queue ?? tracks).filter { playability(of: $0) == .playable }
    }

    private func playability(of track: Track) -> TrackPlayability {
        // Read, not observed: each row watches its own download state, so a
        // transfer elsewhere must not rebuild the whole list.
        if DownloadManager.shared.offlineTracksByID[track.id] != nil { return .playable }
        // With unblock enabled, gray tracks resolve from third-party sources.
        return track.playability(
            privilege: privileges[track.id],
            isLoggedIn: account.isLoggedIn,
            vipType: account.vipType
        )
    }
}

// MARK: - Add to playlist

extension View {
    @ViewBuilder
    func addToPlaylistPicker<Item: Identifiable>(
        item: Binding<Item?>, content: @escaping (Item) -> AddToPlaylistSheet
    ) -> some View {
        #if os(iOS)
        fullScreenCover(item: item) { item in
            content(item).centeredPickerPresentation()
        }
        #else
        sheet(item: item, content: content)
        #endif
    }

    @ViewBuilder
    func addToPlaylistPicker(
        isPresented: Binding<Bool>, content: @escaping () -> AddToPlaylistSheet?
    ) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { content()?.centeredPickerPresentation() }
        #else
        sheet(isPresented: isPresented, content: content)
        #endif
    }
}

struct AddToPlaylistSheet: View {
    let tracks: [Track]
    private let centered: Bool

    init(track: Track) { self.init(tracks: [track]) }
    init(tracks: [Track], centered: Bool = false) {
        self.tracks = tracks
        self.centered = centered
    }

    private struct PickerPlaylist: Identifiable {
        let id: Int
        let rawID: String
        let dirid: Int
        let name: String
        let coverURL: String?
        let trackCount: Int
        let platform: MusicPlatform
        let accountID: String
        let isOtherAccount: Bool

        var rowID: String {
            isOtherAccount ? "\(platform.rawValue):\(accountID):\(rawID)" : "own:\(platform.rawValue):\(rawID)"
        }
    }

    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @ObservedObject private var localStore = LocalPlaylistStore.shared
    @ObservedObject private var settings = SettingsManager.shared
    @AppStorage("libraryShowsOtherAccountsPlaylists") private var libraryShowsOtherAccountsPlaylists = false
    @AppStorage("libraryHiddenOtherAccountScopes") private var libraryHiddenOtherAccountScopes = ""
    @StateObject private var otherAccountPlaylists = OtherAccountPlaylistsModel()
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var creating = false
    @State private var busyPlaylistID: String?
    @State private var statusMessage: String?
    @State private var createAsLocal = false
    @State private var candidatePicker: (track: Track, candidates: [Track], targetPlatform: MusicPlatform, continuation: CheckedContinuation<Track?, Never>)?

    private var isBusy: Bool { creating || busyPlaylistID != nil }
    private var targetPlaylists: [PickerPlaylist] {
        if qqAuth.isActivePlatform {
            var list: [QQMusicAuth.PlaylistSummary] = []
            if settings.showLikedInCreated, let liked = qqAuth.likedPlaylist { list.append(liked) }
            list.append(contentsOf: qqAuth.createdPlaylists)
            return list.compactMap { p in
                let pid = Int(p.id) ?? p.dirid
                guard pid > 0 else { return nil }
                return PickerPlaylist(
                    id: pid,
                    rawID: p.id,
                    dirid: p.dirid,
                    name: p.name,
                    coverURL: p.coverURL.isEmpty ? nil : p.coverURL,
                    trackCount: p.trackCount,
                    platform: .qq,
                    accountID: qqAuth.uin,
                    isOtherAccount: false
                )
            }
        }
        let ownPlatform = account.activePlatform
        let ownAccountID = activeAccountID(for: ownPlatform) ?? ""
        return account.createdPlaylists.map {
            PickerPlaylist(
                id: $0.id,
                rawID: String($0.id),
                dirid: 0,
                name: $0.name,
                coverURL: $0.coverURL,
                trackCount: $0.trackCount,
                platform: ownPlatform,
                accountID: ownAccountID,
                isOtherAccount: false
            )
        }
    }

    private func activeAccountID(for platform: MusicPlatform) -> String? {
        switch platform {
        case .netease: return account.authenticatedAccountID.map(String.init)
        case .qq: return qqAuth.isLoggedIn ? qqAuth.uin : nil
        case .kugou, .qishui, .bodian, .spotify, .appleMusic: return extraAuth.activeAccountID
        }
    }

    private var activeAccountKey: String? {
        let p = account.activePlatform
        return OtherAccountPlaylistsModel.activeAccountKey(platform: p, accountID: activeAccountID(for: p))
    }

    private var otherAccountsTaskKey: String {
        guard libraryShowsOtherAccountsPlaylists else { return "off" }
        let ids = PlaybackSources.shared.savedAccounts()
            .map(\.key)
            .filter { $0 != activeAccountKey }
            .sorted()
        return "picker|\(account.activePlatform.rawValue)|\(activeAccountKey ?? "-")|\(libraryHiddenOtherAccountScopes)|\(ids.joined(separator: ","))"
    }

    private var otherTargetPlaylists: [PickerPlaylist] {
        guard libraryShowsOtherAccountsPlaylists else { return [] }
        let ownPlatform = account.activePlatform
        let ownIDs = Set(account.userPlaylists.map(\.id))
        let normalRows = OtherAccountPlaylistsModel.excludingOwn(
            otherAccountPlaylists.playlists,
            ownPlaylistIDs: ownIDs,
            ownPlatform: ownPlatform
        ).map { row in
            PickerPlaylist(
                id: row.playlist.id,
                rawID: String(row.playlist.id),
                dirid: 0,
                name: row.playlist.name,
                coverURL: row.playlist.coverURL,
                trackCount: row.playlist.trackCount,
                platform: row.platform,
                accountID: row.accountID,
                isOtherAccount: true
            )
        }
        let ownQQIDs: Set<String> = {
            guard ownPlatform == .qq else { return [] }
            let list: [QQMusicAuth.PlaylistSummary] =
                (settings.showLikedInCreated ? (qqAuth.likedPlaylist.map { [$0] } ?? []) : [])
                + qqAuth.createdPlaylists
            return Set(list.map(\.id))
        }()
        let qqRows = OtherAccountPlaylistsModel.excludingOwnQQ(
            otherAccountPlaylists.qqRows,
            ownPlaylistIDs: ownQQIDs
        ).map { row in
            PickerPlaylist(
                id: Int(row.playlist.id) ?? row.playlist.dirid,
                rawID: row.playlist.id,
                dirid: row.playlist.dirid,
                name: row.playlist.name,
                coverURL: row.playlist.coverURL.isEmpty ? nil : row.playlist.coverURL,
                trackCount: row.playlist.trackCount,
                platform: .qq,
                accountID: row.accountID,
                isOtherAccount: true
            )
        }
        return normalRows + qqRows
    }

    @ViewBuilder
    var body: some View {
        #if os(iOS)
        if centered {
            centeredPanel
        } else {
            panel(listHeight: 280).frame(width: 340)
        }
        #else
        panel(listHeight: 280).frame(width: 340)
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    func centeredPickerPresentation() -> some View {
        let picker = AddToPlaylistSheet(tracks: tracks, centered: true)
        // Keep the system backdrop on iOS 16/17; a clear fullscreen cover can hang on iOS 17.
        if #available(iOS 18.0, *) {
            picker.presentationBackground(.clear)
        } else {
            picker
        }
    }

    private var centeredPanel: some View {
        GeometryReader { geometry in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture {
                        guard !isBusy else { return }
                        AppTouchFeedback.perform()
                        dismiss()
                    }
                    .accessibilityHidden(true)

                let listHeight = min(380, max(0, geometry.size.height - 200))
                let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
                let content = panel(listHeight: listHeight, centered: true)
                    .frame(width: min(420, max(0, geometry.size.width - 20)))
                    .accessibilityElement(children: .contain)
                if #available(iOS 26.0, *) {
                    content.appGlassEffect(.regular, in: shape)
                } else {
                    content.appMaterial(.regularMaterial, in: shape)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ClearPresentationBackdrop())
    }
    #endif

    private func panel(listHeight: CGFloat, centered: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("收藏到歌单")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if centered {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .appMaterial(Color.clear, in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                    .disabled(isBusy)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, centered ? 6 : 16)
            .padding(.vertical, centered ? 4 : 16)
            if let statusMessage {
                Text(statusMessage)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .accessibilityIdentifier("addToPlaylistStatus")
            }
            Divider().opacity(0.4)
            if targetPlaylists.isEmpty && otherTargetPlaylists.isEmpty && localStore.playlists.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "还没有创建歌单")
                    .frame(height: min(200, listHeight))
                    .clipped()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if !localStore.playlists.isEmpty {
                            Text("本地聚合歌单")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, 6)
                                .padding(.bottom, 4)
                            ForEach(localStore.playlists) { lp in
                                Button {
                                    addToLocalPlaylist(lp)
                                } label: {
                                    HStack(spacing: 10) {
                                        Group {
                                            if let url = lp.coverURL {
                                                CachedAsyncImage(url: url.absoluteString.resizedImageURL(80), animated: false)
                                            } else {
                                                ZStack {
                                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                        .fill(Theme.accent.opacity(0.15))
                                                    Image(systemName: "square.stack.3d.up.fill")
                                                        .font(.system(size: 14))
                                                        .foregroundStyle(Theme.accent)
                                                }
                                            }
                                        }
                                        .frame(width: 36, height: 36)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(lp.name)
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("跨平台 · \(lp.entries.count) 首")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.interactiveRow)
                                .disabled(isBusy)
                            }
                        }
                        if !targetPlaylists.isEmpty {
                            Text("云端歌单")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, localStore.playlists.isEmpty ? 6 : 12)
                                .padding(.bottom, 4)
                        }
                        ForEach(targetPlaylists, id: \.rowID) { playlist in
                            playlistRowButton(playlist)
                        }
                        if !otherTargetPlaylists.isEmpty {
                            Text("其他平台创建的歌单")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.top, 12)
                                .padding(.bottom, 4)
                            ForEach(otherTargetPlaylists, id: \.rowID) { playlist in
                                playlistRowButton(playlist)
                            }
                        }
                    }
                    .padding(8)
                }
                .frame(height: listHeight)
            }
            Divider().opacity(0.4)
            Toggle("创建为本地聚合歌单（支持所有平台 & iCloud）", isOn: $createAsLocal)
                .font(.system(size: 12))
                .padding(.horizontal, 14)
                .padding(.top, 8)
            #if os(iOS)
            if #available(iOS 26.0, *) {
                GlassEffectContainer(spacing: 8) { createControls }
                    .padding(12)
            } else {
                createControls.padding(12)
            }
            #else
            createControls
                .padding(12)
            #endif
        }
        .task(id: otherAccountsTaskKey) {
            await otherAccountPlaylists.reload(
                enabled: libraryShowsOtherAccountsPlaylists,
                hiddenScopes: OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes),
                excludingAccountKey: activeAccountKey,
                signature: otherAccountsTaskKey
            )
        }
        .sheet(isPresented: Binding(get: { candidatePicker != nil }, set: { if !$0 { candidatePicker?.continuation.resume(returning: nil); candidatePicker = nil } })) {
            if let picker = candidatePicker {
                CrossPlatformCandidatePickerView(
                    originalTitle: picker.track.name,
                    targetPlatform: picker.targetPlatform,
                    candidates: picker.candidates,
                    onSelect: { chosen in
                        let cont = picker.continuation
                        candidatePicker = nil
                        cont.resume(returning: chosen)
                    },
                    onCancel: {
                        let cont = picker.continuation
                        candidatePicker = nil
                        cont.resume(returning: nil)
                    }
                )
            }
        }
    }

    private func playlistRowButton(_ playlist: PickerPlaylist) -> some View {
        Button {
            add(to: playlist)
        } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: playlist.coverURL?.resizedImageURL(80), animated: false)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(playlist.isOtherAccount ? "\(playlist.trackCount) 首 · \(playlist.platform.displayName)" : "\(playlist.trackCount) 首")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if busyPlaylistID == playlist.rowID {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveRow)
        .disabled(isBusy)
    }

    private var createControls: some View {
        HStack(spacing: 8) {
            #if os(iOS)
            inputField
            createButton
            #else
            TextField("新建歌单", text: $newName)
                .textFieldStyle(.roundedBorder)
            createButton
            #endif
        }
    }

    #if os(iOS)
    private var inputField: some View {
        TextField("新建歌单", text: $newName)
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44)
            .modifier(PlaylistInputGlass())
    }
    #endif

    private var createButton: some View {
        Button("创建并收藏") { createAndAdd() }
            #if os(iOS)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .modifier(PlaylistCreateGlass())
            .buttonStyle(.plain)
            #endif
            .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
    }

    private func addToLocalPlaylist(_ playlist: LocalPlaylist) {
        guard !isBusy, !tracks.isEmpty else { return }
        guard localStore.addTracks(tracks, to: playlist.id) else { return }
        dismiss()
        ToastCenter.shared.show("已收藏到「\(playlist.name)」")
    }

    private func resolveTracksForCloud(_ sourceTracks: [Track], targetPlatform: MusicPlatform) async -> [Track]? {
        let target = targetPlatform
        let scope = AccountStore.shared.offlineScope
        var resolved: [Track] = []
        var skippedReasons: [String] = []
        for track in sourceTracks {
            let outcome = await CrossPlatformTrackMatcher.match(track: track, targetPlatform: target)
            switch outcome {
            case .samePlatform(let matched), .unique(let matched):
                resolved.append(matched)
            case .multiple(let candidates):
                let picked: Track? = await withCheckedContinuation { cont in
                    candidatePicker = (track, candidates, target, cont)
                }
                if let picked {
                    resolved.append(picked)
                } else {
                    statusMessage = "已取消选择《\(track.name)》"
                    return nil
                }
            case .searchFailed:
                statusMessage = "匹配请求失败，请稍后重试"
                return nil
            case .noCopyright(let p):
                skippedReasons.append("《\(track.name)》在\(p.shortBadge)暂无版权")
            case .notFound(let p):
                skippedReasons.append("《\(track.name)》在\(p.shortBadge)未找到")
            }
        }
        guard !Task.isCancelled, scope == AccountStore.shared.offlineScope else { return nil }
        if resolved.isEmpty {
            statusMessage = skippedReasons.first ?? "目标平台无法添加所选歌曲"
            return nil
        }
        if !skippedReasons.isEmpty {
            statusMessage = skippedReasons.joined(separator: "；")
        }
        return resolved
    }

    private func add(to playlist: PickerPlaylist) {
        guard !isBusy, !tracks.isEmpty else { return }
        statusMessage = nil
        busyPlaylistID = playlist.rowID
        Task {
            defer { busyPlaylistID = nil }
            do {
                guard let resolved = await resolveTracksForCloud(tracks, targetPlatform: playlist.platform) else { return }
                if playlist.isOtherAccount {
                    try await OtherAccountPlaylistsModel.addTracks(
                        platform: playlist.platform,
                        accountID: playlist.accountID,
                        playlistID: playlist.rawID,
                        dirid: playlist.dirid,
                        tracks: resolved
                    )
                } else {
                    try await MusicAPI.playlistTracks(op: "add", playlistID: playlist.id, trackIDs: resolved.map(\.id))
                }
                PlaylistAddition(platform: playlist.platform, playlistID: playlist.rawID,
                                 accountID: playlist.accountID, tracks: resolved).publish()
                await finishSuccess(playlistName: playlist.name)
            } catch {
                await finishFailure(error)
            }
        }
    }

    private func createAndAdd() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !isBusy, !tracks.isEmpty else { return }
        if createAsLocal {
            guard let created = localStore.createPlaylist(name: name, initialTracks: tracks) else { return }
            dismiss()
            ToastCenter.shared.show("已创建本地聚合歌单「\(created.name)」")
            return
        }
        statusMessage = nil
        creating = true
        Task {
            defer { creating = false }
            do {
                let target = CrossPlatformTrackMatcher.activeTargetPlatform()
                guard let resolved = await resolveTracksForCloud(tracks, targetPlatform: target) else { return }
                if let id = try await MusicAPI.createPlaylist(name: name, isPrivate: false) {
                    try await MusicAPI.playlistTracks(op: "add", playlistID: id, trackIDs: resolved.map(\.id))
                    PlaylistAddition(platform: target, playlistID: String(id),
                                     accountID: activeAccountID(for: target) ?? "", tracks: resolved).publish()
                    await finishSuccess(playlistName: name)
                }
            } catch {
                await finishFailure(error)
            }
        }
    }

    @MainActor
    private func finishSuccess(playlistName: String) async {
        let message = String(localized: "已收藏到「\(playlistName)」", bundle: AppLanguage.bundle)
        // Dismiss first so the toast is not trapped behind this sheet or the
        // Now Playing cover (see #182).
        dismiss()
        ToastCenter.shared.show(message)
        if account.activePlatform == .qq { await qqAuth.refreshLibrary() }
        else { await account.refreshLibrary() }
    }

    @MainActor
    private func finishFailure(_ error: Error) async {
        if PlaylistAddError.isAlreadyInPlaylist(error) {
            let message = String(localized: "歌单中已有此歌曲", bundle: AppLanguage.bundle)
            dismiss()
            ToastCenter.shared.show(message)
            return
        }
        let message = "\(error.localizedDescription)，请检查登录态是否过期"
        statusMessage = message
        ToastCenter.shared.show(message)
    }
}

#if os(iOS)
private struct PlaylistInputGlass: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if #available(iOS 26.0, *) {
            content.appGlassEffect(.regular.interactive(), in: shape)
        } else {
            content.appMaterial(.regularMaterial, in: shape)
        }
    }
}

private struct PlaylistCreateGlass: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        if #available(iOS 26.0, *) {
            content.appGlassEffect(.regular.tint(.blue).interactive(), in: shape, tint: .blue)
        } else {
            content.appMaterial(Color.blue, in: shape, tint: .blue)
        }
    }
}

/// 清除 UIKit `fullScreenCover` 呈现容器自带的全屏半透明黑色 dimming 遮罩，
/// 仅保留弹窗列表本身的自建玻璃背景。
private struct ClearPresentationBackdrop: UIViewRepresentable {
    func makeUIView(context: Context) -> ClearView { ClearView() }
    func updateUIView(_ uiView: ClearView, context: Context) { uiView.clearBackdrop() }

    final class ClearView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            clearBackdrop()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            clearBackdrop()
        }

        func clearBackdrop() {
            backgroundColor = .clear
            var host: UIResponder? = next
            while let current = host {
                if let vc = current as? UIViewController {
                    vc.view.backgroundColor = .clear
                    if let container = vc.presentationController?.containerView {
                        container.backgroundColor = .clear
                        for sub in container.subviews where sub !== vc.view {
                            if String(describing: type(of: sub)).contains("Dimming")
                                || sub.backgroundColor != nil {
                                sub.backgroundColor = .clear
                            }
                        }
                    }
                    break
                }
                host = current.next
            }
        }
    }
}

private struct UndimmedSheetBackdrop: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackgroundInteraction(.enabled)
        } else {
            content
        }
    }
}
#endif

enum PlaylistAddError {
    /// NetEase (and mirrored clients) report an already-present track with a
    /// business code or a Chinese/English "already exists" message.
    static func isAlreadyInPlaylist(_ error: Error) -> Bool {
        if case MusicAPIError.business(_, let message) = error,
           let message, looksLikeDuplicate(message) {
            return true
        }
        return looksLikeDuplicate(error.localizedDescription)
    }

    private static func looksLikeDuplicate(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return text.contains("重复")
            || text.contains("已存在")
            || text.contains("已在歌单")
            || lowered.contains("already")
            || lowered.contains("duplicate")
    }
}
