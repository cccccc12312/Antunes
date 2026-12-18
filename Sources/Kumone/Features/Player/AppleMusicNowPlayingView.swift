#if os(iOS)
import AVFAudio
import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI

private enum AppleMusicMotion {
    static func artwork(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: 0.30)
    }

    static func lyricsSpatial(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40, initialVelocity: 0)
    }

    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }

    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: presented ? 0.40 : 0.24).delay(presented ? 0.08 : 0)
    }

    static func interface(duration: Double, delay: Double = 0, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        if #available(iOS 17, *) {
            return .smooth(duration: duration).delay(delay)
        }
        return .timingCurve(0.4, 0, 0.2, 1, duration: duration).delay(delay)
    }

    static func smooth(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .smooth(duration: duration) }
        return .spring(response: duration, dampingFraction: 1)
    }
}

private struct AppleMusicArtworkFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 0, next.height > 0 { value = next }
    }
}

/// Coda's Apple Music style Now Playing player (`AppleMusic播放器` setting enabled).
struct AppleMusicNowPlayingView: View {
    let onOpenDestination: (Destination) -> Void
    var backgroundColorScheme: ColorScheme = .dark

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    @AppStorage("player.artworkFlow") private var artworkFlow = true
    @AppStorage("player.appleMusicShowsLyrics") private var showsLyrics = false

    private enum ContentPanel: Hashable {
        case lyrics
        case comments
        case queue
    }

    @State private var activePanel: ContentPanel = .lyrics
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    @State private var lyricBackdropLightness = 0.0
    @StateObject private var motionCover = MotionCoverModel()

    @State private var artworkFrame: CGRect = .zero
    @State private var controlsCollapsed = false
    @State private var controlsActivityGeneration = 0
    @State private var controlsInteractionActive = false
    @State private var suppressLyricsTapUntil = Date.distantPast

    @State private var showAddToPlaylist = false
    @State private var showLyricSize = false
    @State private var showSoundEffects = false
    @State private var commentsTrackSheet: Track?
    @State private var playlistSheetTrack: Track?

    private struct MotionCoverRequest: Equatable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && settings.motionCoverEnabled && !reduceMotion
    }

    private var showsArtwork: Bool {
        !showsLyrics && activePanel == .lyrics
    }

    private var usesLyricsInterface: Bool {
        activePanel == .lyrics && showsLyrics && player.lyrics?.isEmpty == false
    }

    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1200)
    }

    private var artworkImage: PlatformImage? {
        loadedArtwork.image(for: currentArtworkURL)
    }

    private var colors: ArtworkColors {
        artworkImage == nil ? .fallback : loadedArtworkColors
    }

    private var backdropInk: Color {
        if motionCoverEnabled && motionCover.isReady(for: player.currentTrack) && showsArtwork {
            return .white
        }
        let gain = backgroundColorScheme == .dark ? 0.73 : 0.98
        return artworkFlow && lyricBackdropLightness * gain > 0.50 ? .black : .white
    }

    var body: some View {
        GeometryReader { geo in
            let isPortrait = geo.size.width < 600 || geo.size.height > geo.size.width
            ZStack {
                backdrop(isPortrait: isPortrait)
                if isPortrait {
                    portraitBody(size: geo.size)
                } else {
                    landscapeBody(size: geo.size)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .preferredColorScheme(.dark)
        .environment(\.playerBackdropInk, backdropInk)
        .environment(\.applePlayerSystemFont, true)
        .soundEffectsPresentation(isPresented: $showSoundEffects, settings: settings)
        .addToPlaylistPicker(isPresented: $showAddToPlaylist) {
            player.currentTrack.map { AddToPlaylistSheet(track: $0) }
        }
        .sheet(isPresented: $showLyricSize) {
            LyricSizeSheet(appleMusic: true)
        }
        .sheet(item: $commentsTrackSheet) { track in
            SongCommentsView(track: track)
        }
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { onOpenDestination(.downloaded) },
            enabled: player.showNowPlaying))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying))
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled, presented: player.showNowPlaying)) {
            guard player.showNowPlaying else { return }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        .onChange(of: player.currentTrack?.id) { _ in
            restartIdleTimer()
        }
        .onChange(of: player.showNowPlaying) { shown in
            if shown {
                registerActivity()
            }
        }
        .onChange(of: activePanel) { _ in
            registerActivity()
        }
        .onChange(of: usesLyricsInterface) { usesLyrics in
            if usesLyrics || player.lyrics == nil {
                restartIdleTimer()
            } else {
                registerActivity()
            }
        }
        .onChange(of: player.isPlaying) { _ in
            registerActivity()
        }
        .onChange(of: settings.hideTransportWhilePlaying) { _ in
            registerActivity()
        }
        .onChange(of: voiceOverEnabled) { _ in
            registerActivity()
        }
        .onAppear {
            if showsArtwork {
                registerActivity()
            } else {
                restartIdleTimer()
            }
        }
        .task(id: controlsActivityGeneration) {
            guard settings.hideTransportWhilePlaying, !showsArtwork, player.isPlaying,
                  usesLyricsInterface, !controlsCollapsed, !voiceOverEnabled,
                  !controlsInteractionActive else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, usesLyricsInterface else { return }
            setControlsVisible(false)
        }
    }

    // MARK: - Backdrop

    @ViewBuilder
    private func backdrop(isPortrait: Bool) -> some View {
        let showsMotion = isPortrait && showsArtwork && motionCoverEnabled && motionCover.isReady(for: player.currentTrack)
        Group {
            if artworkFlow {
                PlayerFlowArtwork(
                    key: player.currentTrack?.album.picUrl,
                    preview: artworkImage,
                    colors: colors,
                    playing: player.isPlaying && !showsMotion
                )
                .environment(\.colorScheme, backgroundColorScheme)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [colors.primary, colors.secondary],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.35)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .ignoresSafeArea()
            }
        }
        .overlay {
            if let cover = motionCover.cover, isPortrait, motionCoverEnabled {
                NowPlayingMotionCover(
                    cover: cover,
                    playing: showsMotion && player.isPlaying && player.showNowPlaying,
                    onReady: { motionCover.markReady(cover) }
                )
                .opacity(showsMotion ? 1 : 0)
                .animation(.easeInOut(duration: 0.45), value: showsMotion)
                .id(cover.url)
            }
        }
    }

    // MARK: - Portrait Apple Music Layout

    private func portraitBody(size: CGSize) -> some View {
        let isNarrow = size.width < 600
        let horizontalInset: CGFloat = isNarrow ? 24 : min(72, size.width * 0.06)
        let width = max(0, min(size.width - horizontalInset * 2, 960))
        let controlsWidth = UIDevice.current.userInterfaceIdiom == .pad
            ? max(0, width)
            : max(0, min(width - 16, 420))
        let scale = min(1.15, max(0.95, controlsWidth / 356))
        let progressHeight = 52 * scale
        let progressGap = 24 * scale
        let transportHeight = 82 * scale
        let transportGap = 36 * scale
        let volumeHeight = 32 * scale
        let utilityGap = 4 * scale
        let utilityHeight = 50 * scale
        let controlsHeight = progressHeight + progressGap + transportHeight + transportGap + volumeHeight + utilityGap + utilityHeight
        let showsFullControls = activePanel == .lyrics
        let coverHeaderDim: CGFloat = 72
        let motionReady = motionCoverEnabled && motionCover.isReady(for: player.currentTrack)
        let headerLeading = (width - controlsWidth) / 2

        return ZStack(alignment: .bottom) {
            VStack(spacing: isNarrow ? 6 : 12) {
                compactHeader(width: controlsWidth, thumbSize: coverHeaderDim)
                    .offset(y: showsArtwork && !reduceMotion ? 40 : 0)
                    .opacity(showsArtwork ? 0 : 1)
                    .animation(AppleMusicMotion.header(presented: !showsArtwork, reduced: reduceMotion), value: showsArtwork)

                inlinePanelContent(controlsCollapsed: controlsCollapsed, controlsHeight: controlsHeight)
                    .environment(\.nowPlayingLyricsPresented, !showsArtwork)
                    .environment(\.nowPlayingLyricsInterface, usesLyricsInterface ? NowPlayingLyricsInterface(
                        isVisible: !controlsCollapsed,
                        bottomOverlayHeight: controlsHeight,
                        onVisibilityChange: { setControlsVisible($0) },
                        onInteraction: toggleControlsFromTap
                    ) : nil)
                    .padding(.bottom, showsFullControls ? 0 : utilityHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .scaleEffect(showsArtwork && !reduceMotion ? 0.90 : 1)
                    .opacity(showsArtwork ? 0 : 1)
                    .animation(AppleMusicMotion.lyricsSpatial(reduced: reduceMotion), value: showsArtwork)
                    .animation(AppleMusicMotion.opacity(reduced: reduceMotion), value: showsArtwork)
            }
            .frame(width: controlsWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            GeometryReader { available in
                let metadataHeight: CGFloat = 56
                let maxCover = max(0, min(width, available.size.height - controlsHeight - metadataHeight - 32))
                VStack(spacing: 0) {
                    Button {
                        withAnimation(AppleMusicMotion.artwork(reduced: reduceMotion)) {
                            activePanel = .lyrics
                            showsLyrics = true
                            controlsCollapsed = false
                        }
                        restartIdleTimer()
                    } label: {
                        Color.clear
                            .frame(width: maxCover, height: maxCover)
                            .contentShape(Rectangle())
                            .background {
                                GeometryReader { g in
                                    Color.clear.preference(
                                        key: AppleMusicArtworkFrameKey.self,
                                        value: g.frame(in: .named("AppleMusicPortraitSpace"))
                                    )
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if !motionReady, motionCoverEnabled, case .downloading(let fraction) = motionCover.loadProgress {
                        motionCoverProgressBadge(fraction)
                            .padding(.top, 8)
                            .transition(.opacity)
                    }

                    trackMetadataRow(width: controlsWidth)
                        .frame(minHeight: metadataHeight)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 20)
                        .padding(.bottom, 12)
                    Color.clear.frame(height: controlsHeight)
                        .accessibilityHidden(true)
                }
                .frame(width: width, height: available.size.height)
            }
            .offset(y: showsArtwork || reduceMotion ? 0 : -300)
            .opacity(showsArtwork ? 1 : 0)
            .allowsHitTesting(showsArtwork)
            .accessibilityHidden(!showsArtwork)
            .animation(AppleMusicMotion.smooth(duration: showsArtwork ? 0.22 : 0.24).delay(showsArtwork ? 0.07 : 0), value: showsArtwork)

            VStack(spacing: 0) {
                if showsFullControls {
                    portraitControlLayer(offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                        NowPlayingScrubber(trackHeight: 7 * scale)
                            .frame(height: progressHeight)
                    }
                    Color.clear.frame(height: progressGap)
                    portraitControlLayer(offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                        transportControlsRow(height: transportHeight)
                    }
                    Color.clear.frame(height: transportGap)
                    portraitControlLayer(offset: 148, showDelay: 0.075, hideDelay: 0.025) {
                        AppleMusicSystemVolumeSlider()
                            .frame(height: volumeHeight)
                    }
                    Color.clear.frame(height: utilityGap)
                    portraitControlLayer(offset: 128, showDelay: 0.10, hideDelay: 0) {
                        utilityBar.frame(height: utilityHeight)
                    }
                } else {
                    utilityBar.frame(height: utilityHeight)
                }
            }
            .frame(width: controlsWidth)
            .allowsHitTesting(!showsFullControls || !controlsCollapsed)
            .accessibilityHidden(showsFullControls && controlsCollapsed)
            .background {
                // 隐藏后保留原操控栏的点击区域，避免点到后面的歌词。
                Color.clear
                    .frame(width: showsFullControls && controlsCollapsed ? size.width : controlsWidth)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard controlsCollapsed, usesLyricsInterface,
                              Date() >= suppressLyricsTapUntil else { return }
                        registerActivity()
                    }
            }
            .background {
                AppleMusicControlsTouchObserver(isEnabled: !controlsCollapsed) { active in
                    controlsInteractionActive = active
                }
            }
            .onChange(of: controlsInteractionActive) { _ in
                registerActivity()
            }
        }
        .frame(width: width)
        .overlay {
            sharedFloatingArtwork(expanded: showsArtwork, headerLeading: headerLeading, headerSize: coverHeaderDim)
        }
        .coordinateSpace(name: "AppleMusicPortraitSpace")
        .onPreferenceChange(AppleMusicArtworkFrameKey.self) { frame in
            guard frame.width > 0, frame.height > 0, frame.minX.isFinite, frame.minY.isFinite else { return }
            if abs(frame.minX - artworkFrame.minX) > 0.5
                || abs(frame.minY - artworkFrame.minY) > 0.5
                || abs(frame.width - artworkFrame.width) > 0.5
                || abs(frame.height - artworkFrame.height) > 0.5 {
                artworkFrame = frame
            }
        }
        .padding(.top, UIDevice.current.userInterfaceIdiom == .pad ? 64 : 34)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    @ViewBuilder
    private func portraitControlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .offset(y: controlsCollapsed && !reduceMotion ? offset : 0)
            .opacity(controlsCollapsed ? 0 : 1)
            .animation(
                AppleMusicMotion.interface(
                    duration: 0.24,
                    delay: controlsCollapsed ? hideDelay : showDelay,
                    reduced: reduceMotion
                ),
                value: controlsCollapsed
            )
    }

    @ViewBuilder
    private func sharedFloatingArtwork(expanded: Bool, headerLeading: CGFloat, headerSize: CGFloat) -> some View {
        if artworkFrame.width > 0 {
            let targetFrame = expanded
                ? artworkFrame
                : CGRect(x: headerLeading, y: 0, width: headerSize, height: headerSize)
            let pausedInset = expanded && !player.isPlaying ? targetFrame.width * (1 - 0.74) / 2 : 0
            let displayed = targetFrame.insetBy(dx: pausedInset, dy: pausedInset)
            let motionReady = motionCoverEnabled && motionCover.isReady(for: player.currentTrack)
            AppleMusicPortraitArtwork(image: artworkImage, isArtworkPage: expanded, isPlaying: player.isPlaying)
                .frame(width: displayed.width, height: displayed.height)
                .position(x: displayed.midX, y: displayed.midY)
                .animation(AppleMusicMotion.artwork(reduced: reduceMotion), value: expanded)
                .animation(reduceMotion ? nil : AppleMusicMotion.smooth(duration: 0.48), value: player.isPlaying)
                .opacity(expanded && motionReady ? 0 : 1)
                .animation(.easeInOut(duration: 0.35), value: expanded && motionReady)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func compactHeader(width: CGFloat, thumbSize: CGFloat) -> some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(AppleMusicMotion.artwork(reduced: reduceMotion)) {
                    activePanel = .lyrics
                    showsLyrics = false
                    controlsCollapsed = false
                }
            } label: {
                Color.clear
                    .frame(width: thumbSize, height: thumbSize)
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回封面")

            trackMetadataRow(width: max(0, width - thumbSize - 12), showsAlbum: activePanel != .lyrics)
        }
        .frame(width: width)
        .frame(minHeight: max(72, 56))
        .fixedSize(horizontal: false, vertical: true)
    }

    private func trackMetadataRow(width: CGFloat, showsAlbum: Bool = true) -> some View {
        let actionsWidth: CGFloat = player.currentTrack == nil ? 0 : 88 + 16
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    MarqueeText(
                        text: player.currentTrack?.name ?? "",
                        fontSize: 20,
                        fontWeight: .semibold,
                        tint: PlatformColor.white,
                        hugsText: true
                    )
                    .frame(height: 24)
                    .layoutPriority(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .title3,
                        color: .white.opacity(0.62),
                        showsAlbum: showsAlbum,
                        scrolls: true,
                        platformFont: .preferredFont(forTextStyle: .title3),
                        onOpenDestination: openDestinationAndDismiss
                    )
                }
            }
            .frame(width: max(0, width - actionsWidth), alignment: .leading)
            .clipped()
            .frame(maxWidth: .infinity, alignment: .leading)

            if let track = player.currentTrack {
                let isLiked = account.isLiked(track)
                FavoriteAccountButton(track: track) {
                    ZStack {
                        Image(systemName: "star").opacity(isLiked ? 0 : 1)
                        Image(systemName: "star.fill").opacity(isLiked ? 1 : 0)
                    }
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.white)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isLiked)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(isLiked ? "取消喜欢" : "喜欢")

                trackMoreMenu(track: track)
            }
        }
        .frame(width: width)
    }

    @ViewBuilder
    private func inlinePanelContent(controlsCollapsed: Bool, controlsHeight: CGFloat) -> some View {
        switch activePanel {
        case .lyrics:
            NowPlayingLyricsPager(
                isShown: !showsArtwork,
                horizontalInset: 0,
                suppressLyricsTapUntil: $suppressLyricsTapUntil
            ) {
                if let lyrics = player.lyrics, !lyrics.isEmpty {
                    AppleMusicLyricsColumn(lyrics: lyrics).id(player.currentTrack?.id)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "quote.bubble")
                            .font(.system(size: 32, weight: .light))
                        Text("暂无歌词")
                            .font(.subheadline)
                    }
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(AppleMusicMotion.artwork(reduced: reduceMotion)) {
                            showsLyrics = false
                        }
                    }
                }
            }
        case .comments:
            if let track = player.currentTrack {
                AppleMusicInlineCommentsView(track: track)
                    .id(track.id)
            }
        case .queue:
            AppleMusicInlineQueueView()
        }
    }

    // MARK: - Transport & Bottom Utility Bar

    private func transportControlsRow(height: CGFloat) -> some View {
        HStack(spacing: 0) {
            if player.isFMMode {
                Button {
                    player.fmTrash()
                    registerActivity()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: height)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("不喜欢，换一首")
            } else {
                Button {
                    player.previous()
                    registerActivity()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: height)
                }
                .buttonStyle(.pressable)
                .accessibilityLabel("上一首")
            }

            Button {
                player.togglePlayPause()
                registerActivity()
            } label: {
                playPauseSymbolImage
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: height)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button {
                player.next()
                registerActivity()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: height)
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("下一首")
        }
    }

    private var utilityBar: some View {
        HStack(spacing: 0) {
            AppleMusicPlaybackDeviceButton(showsName: true)
                .layoutPriority(-1)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                playbackModeButton
                panelToggleButton(
                    icon: "text.bubble",
                    label: "歌曲评论",
                    selected: activePanel == .comments
                ) {
                    activePanel = activePanel == .comments ? .lyrics : .comments
                    registerActivity()
                }
                .disabled(player.currentTrack == nil)

                panelToggleButton(
                    icon: "list.bullet",
                    label: "待播清单",
                    selected: activePanel == .queue
                ) {
                    activePanel = activePanel == .queue ? .lyrics : .queue
                    registerActivity()
                }

                panelToggleButton(
                    icon: "quote.bubble",
                    label: "歌词",
                    selected: activePanel == .lyrics && showsLyrics
                ) {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        controlsCollapsed = false
                    }
                    withAnimation(AppleMusicMotion.artwork(reduced: reduceMotion)) {
                        if activePanel == .lyrics {
                            showsLyrics.toggle()
                        } else {
                            activePanel = .lyrics
                            showsLyrics = true
                        }
                    }
                    registerActivity()
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var playbackModeButton: some View {
        Menu {
            Button {
                player.applyPlaybackMode(.shuffle)
                registerActivity()
            } label: {
                if player.repeatMode != .one && player.shuffleEnabled {
                    Label("随机播放", systemImage: "checkmark")
                } else {
                    Label("随机播放", systemImage: "shuffle")
                }
            }
            Button {
                player.applyPlaybackMode(.loopAll)
                registerActivity()
            } label: {
                if player.repeatMode != .one && !player.shuffleEnabled {
                    Label("列表循环", systemImage: "checkmark")
                } else {
                    Label("列表循环", systemImage: "repeat")
                }
            }
            Button {
                player.applyPlaybackMode(.loopOne)
                registerActivity()
            } label: {
                if player.repeatMode == .one {
                    Label("单曲循环", systemImage: "checkmark")
                } else {
                    Label("单曲循环", systemImage: "repeat.1")
                }
            }
        } label: {
            Image(systemName: currentPlayModeIcon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .tint(.white)
        .accessibilityLabel("播放方式：\(currentPlayModeTitle)")
    }

    private func panelToggleButton(
        icon: String,
        label: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: - Landscape Apple Music Layout

    private func landscapeBody(size: CGSize) -> some View {
        let horizontalInset: CGFloat = 24
        let coverSize = max(140, min(320, size.width * 0.34, size.height - 290))
        return HStack(spacing: 28) {
            VStack(spacing: 14) {
                Button {
                    withAnimation(AppleMusicMotion.artwork(reduced: reduceMotion)) {
                            activePanel = .lyrics
                            showsLyrics = true
                            controlsCollapsed = false
                        }
                        restartIdleTimer()
                } label: {
                    AppleMusicPortraitArtwork(image: artworkImage, isArtworkPage: true, isPlaying: player.isPlaying)
                        .frame(width: coverSize, height: coverSize)
                }
                .buttonStyle(.plain)

                trackMetadataRow(width: max(coverSize, 280))
                NowPlayingScrubber(trackHeight: 7)
                    .frame(width: max(coverSize, 280))
                transportControlsRow(height: 52)
                    .frame(width: max(coverSize, 280))
                AppleMusicSystemVolumeSlider()
                    .frame(width: max(coverSize, 280), height: 28)
            }
            .frame(maxWidth: size.width * 0.46)

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Spacer()
                    panelToggleButton(icon: "quote.bubble", label: "歌词", selected: activePanel == .lyrics) {
                        activePanel = .lyrics
                    }
                    panelToggleButton(icon: "text.bubble", label: "歌曲评论", selected: activePanel == .comments) {
                        activePanel = .comments
                    }
                    panelToggleButton(icon: "list.bullet", label: "待播清单", selected: activePanel == .queue) {
                        activePanel = .queue
                    }
                    RoutePickerButton(diameter: 40, glyphSize: 16, tint: .white.opacity(0.82), background: .clear)
                }

                Group {
                    switch activePanel {
                    case .lyrics:
                        if let lyrics = player.lyrics, !lyrics.isEmpty {
                            AppleMusicLyricsColumn(lyrics: lyrics).id(player.currentTrack?.id)
                        } else {
                            Text("暂无歌词")
                                .foregroundStyle(.white.opacity(0.5))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    case .comments:
                        if let track = player.currentTrack {
                            RegularCommentsPanel(track: track)
                                .id(track.id)
                                .environment(\.colorScheme, .dark)
                        }
                    case .queue:
                        AppleMusicInlineQueueView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 20)
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Helpers

    private func trackMoreMenu(track: Track) -> some View {
        Menu {
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrackSheet = track
            }
            PlaybackSourceMenu()
            Menu {
                ForEach(player.availableLyricsSources(for: track)) { source in
                    Button {
                        player.selectLyricsSource(source, for: track)
                    } label: {
                        if player.lyricsSource(for: track) == source {
                            Label(source.title, systemImage: "checkmark")
                        } else {
                            Text(source.title)
                        }
                    }
                }
            } label: {
                Label("歌词来源", systemImage: "text.quote")
            }
            Divider()
            Button {
                showLyricSize = true
            } label: {
                Label("歌词显示", systemImage: "textformat.size")
            }
            Toggle(isOn: $settings.hideTransportWhilePlaying) {
                Label("播放时收起操控栏", systemImage: "rectangle.compress.vertical")
            }
            Toggle(isOn: $artworkFlow) {
                Label("背景流光", systemImage: "sparkles")
            }
            TrackDownloadActions(track: track, showsIcons: true)
            Divider()
            Button {
                player.addToPlayNext(track)
            } label: {
                Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }
            Divider()
            Button {
                showSoundEffects = true
            } label: {
                Label("音效", systemImage: "waveform")
            }
            Menu {
                Button { player.applyPlaybackMode(.shuffle) } label: {
                    if player.repeatMode != .one && player.shuffleEnabled {
                        Label("随机播放", systemImage: "checkmark")
                    } else {
                        Label("随机播放", systemImage: "shuffle")
                    }
                }
                Button { player.applyPlaybackMode(.loopAll) } label: {
                    if player.repeatMode != .one && !player.shuffleEnabled {
                        Label("列表循环", systemImage: "checkmark")
                    } else {
                        Label("列表循环", systemImage: "repeat")
                    }
                }
                Button { player.applyPlaybackMode(.loopOne) } label: {
                    if player.repeatMode == .one {
                        Label("单曲循环", systemImage: "checkmark")
                    } else {
                        Label("单曲循环", systemImage: "repeat.1")
                    }
                }
            } label: {
                Label(currentPlayModeTitle, systemImage: currentPlayModeIcon)
            }
            TrackBlacklistMenu(track: track, showsIcons: true)
            SleepTimerMenu(player: player)
            Divider()
            Button {
                Platform.copyToPasteboard(
                    string: Upstream.songPageURL(id: track.id)?.absoluteString ?? ""
                )
                ToastCenter.shared.show(String(localized: "链接已复制"))
            } label: {
                Label("复制链接", systemImage: "link")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .tint(.white)
        .buttonStyle(.pressable)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
    }

    private var currentPlayModeTitle: String {
        if player.repeatMode == .one { return "单曲循环" }
        return player.shuffleEnabled ? "随机播放" : "列表循环"
    }

    private var currentPlayModeIcon: String {
        if player.repeatMode == .one { return "repeat.1" }
        return player.shuffleEnabled ? "shuffle" : "repeat"
    }

    @ViewBuilder
    private var playPauseSymbolImage: some View {
        let img = Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
        if #available(iOS 17.0, *) {
            img.contentTransition(.symbolEffect(.replace))
        } else {
            img
        }
    }

    @ViewBuilder
    private func motionCoverProgressBadge(_ fraction: Double) -> some View {
        let clamped = min(max(fraction, 0), 1)
        HStack(spacing: 8) {
            ProgressView(value: clamped, total: 1)
                .progressViewStyle(.linear)
                .tint(.white.opacity(0.9))
                .frame(width: 96)
            Text("动态封面 \(Int((clamped * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.white.opacity(0.1), in: Capsule())
    }

    private func registerActivity() {
        controlsActivityGeneration &+= 1
        withAnimation(AppleMusicMotion.interface(duration: 0.34, reduced: reduceMotion)) {
            controlsCollapsed = false
        }
    }

    private func restartIdleTimer() {
        controlsActivityGeneration &+= 1
    }

    private func toggleControlsFromTap() {
        guard settings.hideTransportWhilePlaying, !controlsCollapsed, usesLyricsInterface,
              !voiceOverEnabled, !controlsInteractionActive else {
            registerActivity()
            return
        }
        controlsActivityGeneration &+= 1
        withAnimation(AppleMusicMotion.interface(duration: 0.34, reduced: reduceMotion)) {
            controlsCollapsed = true
        }
    }

    private func setControlsVisible(_ visible: Bool) {
        if visible {
            registerActivity()
        } else {
            guard settings.hideTransportWhilePlaying, player.isPlaying, usesLyricsInterface,
                  !voiceOverEnabled, !controlsCollapsed, !controlsInteractionActive else { return }
            controlsActivityGeneration &+= 1
            withAnimation(AppleMusicMotion.interface(duration: 0.34, reduced: reduceMotion)) {
                controlsCollapsed = true
            }
        }
    }

    private func openDestinationAndDismiss(_ destination: Destination) {
        onOpenDestination(destination)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            player.showNowPlaying = false
        }
    }

    private func loadArtwork() async {
        lyricBackdropLightness = 0
        loadedArtworkColors = .fallback
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtwork = CachedImageState()
            return
        }
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image { applyArtwork(image, for: url, cacheKey: urlString) }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        lyricBackdropLightness = Self.artworkLightness(image)
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
    }

    private static func artworkLightness(_ image: PlatformImage) -> Double {
        guard let cg = image.cgImageRef else { return 0 }
        var pixels = [UInt8](repeating: 0, count: 12 * 12 * 4)
        return pixels.withUnsafeMutableBytes { bytes -> Double in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                    data: bytes.baseAddress,
                    width: 12,
                    height: 12,
                    bitsPerComponent: 8,
                    bytesPerRow: 48,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else { return 0 }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 12, height: 12))
            var total = 0.0
            for i in stride(from: 0, to: bytes.count, by: 4) {
                total += Double(bytes[i]) * 0.299 + Double(bytes[i + 1]) * 0.587 + Double(bytes[i + 2]) * 0.114
            }
            return total / (144 * 255)
        }
    }
}

private struct AppleMusicPortraitArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: PlatformImage?
    let isArtworkPage: Bool
    let isPlaying: Bool

    @State private var bounceScale: CGFloat = 1

    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.06))
            .overlay {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .scaleEffect(bounceScale)
            .shadow(
                color: .black.opacity(isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0),
                radius: isArtworkPage ? (isPlaying ? 26 : 14) : 0,
                y: isArtworkPage ? (isPlaying ? 15 : 8) : 0
            )
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: isPlaying)
            .task(id: isArtworkPage && isPlaying && !reduceMotion) {
                resetBounce()
                guard isArtworkPage && isPlaying && !reduceMotion else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.17)) { bounceScale = 1.055 }
                do { try await Task.sleep(for: .milliseconds(170)) } catch { return }
                guard !Task.isCancelled else { return }
                if #available(iOS 17, *) {
                    withAnimation(.spring(duration: 0.42, bounce: 0.24)) { bounceScale = 1 }
                } else {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.76)) { bounceScale = 1 }
                }
            }
    }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { bounceScale = 1 }
    }
}

private struct AppleMusicInlineCommentsView: View {
    let track: Track
    @StateObject private var content: SongCommentsContent

    init(track: Track) {
        self.track = track
        _content = StateObject(wrappedValue: SongCommentsContent(track: track))
    }

    var body: some View {
        SongCommentsList(track: track, content: content)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.colorScheme, .dark)
            .onAppear {
                if content.phase == .idle {
                    Task { await content.loadFirstPage() }
                }
            }
    }
}

private struct AppleMusicInlineQueueView: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let entries = player.playbackList
        VStack(spacing: 8) {
            HStack {
                Text("待播清单 · \(entries.count) 首")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Menu {
                    Button("随机播放") { player.applyPlaybackMode(.shuffle) }
                    Button("列表循环") { player.applyPlaybackMode(.loopAll) }
                    Button("单曲循环") { player.applyPlaybackMode(.loopOne) }
                } label: {
                    Label(modeTitle, systemImage: modeIcon)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.white.opacity(0.12), in: Capsule())
                }
                .disabled(player.isFMMode)
            }
            .padding(.top, 4)

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 10) {
                        PlaybackHandoffList()
                        ForEach(entries) { entry in
                            HStack(spacing: 10) {
                                Button {
                                    player.jumpToPlaylistEntry(entry)
                                } label: {
                                    HStack(spacing: 10) {
                                        CachedAsyncImage(url: entry.track.album.picUrl?.resizedImageURL(96), animated: false)
                                            .frame(width: 44, height: 44)
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.track.name)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(entry.isCurrent ? Theme.accent : .white)
                                                .lineLimit(1)
                                            Text(entry.track.artistNames)
                                                .font(.subheadline)
                                                .foregroundStyle(.white.opacity(0.62))
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                        if entry.isCurrent {
                                            PlayingIndicator(animating: player.isPlaying)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if !entry.isCurrent {
                                    Button {
                                        player.removePlaylistEntry(entry)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.55))
                                            .frame(width: 34, height: 34)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onAppear {
                    if let current = entries.first(where: \.isCurrent) {
                        DispatchQueue.main.async {
                            proxy.scrollTo(current.id, anchor: .center)
                        }
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var modeTitle: String {
        if player.repeatMode == .one { return "单曲循环" }
        return player.shuffleEnabled ? "随机播放" : "列表循环"
    }

    private var modeIcon: String {
        if player.repeatMode == .one { return "repeat.1" }
        return player.shuffleEnabled ? "shuffle" : "repeat"
    }
}

private struct AppleMusicPlaybackDeviceButton: View {
    var showsName = true
    var tint: Color = .white.opacity(0.85)
    var iconSize: CGFloat = 19
    var controlWidth: CGFloat = 44
    var controlHeight: CGFloat = 44

    @State private var deviceName = ""
    @State private var deviceSymbol = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    #if targetEnvironment(simulator)
    @State private var showsSimulatorNotice = false
    #endif

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: deviceSymbol)
                .frame(width: min(24, controlWidth))
                .font(.system(size: iconSize, weight: .medium))
                .offset(x: showsName ? 0 : 4)
            if showsName {
                Text(deviceName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .foregroundStyle(tint)
        .padding(.horizontal, showsName ? 8 : 0)
        .frame(minWidth: controlWidth, maxWidth: showsName ? nil : controlWidth, minHeight: controlHeight)
        .accessibilityHidden(true)
        .overlay {
            #if targetEnvironment(simulator)
            Button {
                showsSimulatorNotice = true
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("隔空播放，当前设备：\(deviceName)")
            .alert("播放设备", isPresented: $showsSimulatorNotice) {
                Button("好", role: .cancel) {}
            } message: {
                Text("当前为 iOS 模拟器，声音通过 Mac 输出。请在 Mac 的声音设置中切换输出设备；AirPlay 和蓝牙设备选择需在 iPhone 或 iPad 真机上使用。")
            }
            #else
            PublicAirPlayHitOverlay(accessibilityName: "隔空播放，当前设备：\(deviceName)")
            #endif
        }
        .onAppear(perform: updateDeviceName)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: RunLoop.main)) { _ in
            updateDeviceName()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            updateDeviceName()
        }
    }

    private func updateDeviceName() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        var seen = Set<String>()
        let names = outputs.map { output in
            output.portType == .builtInSpeaker || output.portType == .builtInReceiver
                ? UIDevice.current.model : output.portName
        }.filter { !$0.isEmpty && seen.insert($0).inserted }
        deviceName = names.isEmpty ? UIDevice.current.model : names.joined(separator: "、")
        deviceSymbol = outputs.first.map(Self.symbol(for:))
            ?? (UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
    }

    private static func symbol(for output: AVAudioSessionPortDescription) -> String {
        let name = output.portName.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        switch output.portType {
        case .builtInSpeaker, .builtInReceiver:
            return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            if name.contains("airpodsmax") { return "airpodsmax" }
            if name.contains("airpodspro") { return "airpodspro" }
            if name.contains("airpods") { return "airpods" }
            return "headphones"
        case .headphones:
            return "headphones"
        case .airPlay:
            if name.contains("homepodmini") { return "homepodmini" }
            if name.contains("homepod") { return "homepod" }
            if name.contains("appletv") { return "appletv" }
            if name.contains("macbook") { return "laptopcomputer" }
            if name.contains("mac") { return "desktopcomputer" }
            return "hifispeaker"
        case .HDMI, .displayPort:
            return "display"
        default:
            return "hifispeaker"
        }
    }

    private struct PublicAirPlayHitOverlay: UIViewRepresentable {
        let accessibilityName: String

        func makeUIView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.backgroundColor = .clear
            picker.tintColor = .clear
            picker.activeTintColor = .clear
            picker.prioritizesVideoDevices = false
            picker.accessibilityLabel = accessibilityName
            return picker
        }

        func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
            uiView.accessibilityLabel = accessibilityName
        }
    }
}

private struct AppleMusicSystemVolumeSlider: View {
    @StateObject private var volume = VolumeObserver()

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: volume.level <= 0.01 ? "speaker.fill" : "speaker.wave.1.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))
            VolumeBridge()
                .frame(maxWidth: .infinity)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))
        }
    }

    private final class VolumeObserver: ObservableObject {
        @Published private(set) var level = Double(AVAudioSession.sharedInstance().outputVolume)
        private var observation: NSKeyValueObservation?

        init() {
            observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.level = Double(AVAudioSession.sharedInstance().outputVolume)
                }
            }
        }
    }

    private struct VolumeBridge: UIViewRepresentable {
        func makeUIView(context: Context) -> AppleMusicMPVolumeView {
            AppleMusicMPVolumeView()
        }
        func updateUIView(_ view: AppleMusicMPVolumeView, context: Context) {}
        func sizeThatFits(_ proposal: ProposedViewSize, uiView: AppleMusicMPVolumeView, context: Context) -> CGSize? {
            CGSize(width: proposal.width ?? 200, height: proposal.height ?? 32)
        }
    }

    private final class AppleMusicMPVolumeView: MPVolumeView {
        private let rail = UIView()
        private let trackLayer = CALayer()
        private let fillLayer = CALayer()
        private var obs: NSKeyValueObservation?
        private weak var trackedSlider: UISlider?

        init() {
            super.init(frame: CGRect(x: 0, y: 0, width: 200, height: 32))
            backgroundColor = .clear
            showsRouteButton = false
            showsVolumeSlider = true
            rail.isUserInteractionEnabled = false
            rail.backgroundColor = .clear
            trackLayer.backgroundColor = UIColor.white.withAlphaComponent(0.24).cgColor
            fillLayer.backgroundColor = UIColor.white.withAlphaComponent(0.92).cgColor
            rail.layer.addSublayer(trackLayer)
            rail.layer.addSublayer(fillLayer)
            addSubview(rail)
            obs = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRail() }
            }
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            let h: CGFloat = 7
            let y = (bounds.height - h) / 2
            rail.frame = CGRect(x: 0, y: y, width: bounds.width, height: h)
            trackLayer.frame = rail.bounds
            trackLayer.cornerRadius = h / 2
            if let slider = subviews.compactMap({ $0 as? UISlider }).first {
                slider.frame = bounds
                let transparent = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
                slider.setMinimumTrackImage(transparent, for: .normal)
                slider.setMaximumTrackImage(transparent, for: .normal)
                slider.setThumbImage(transparent, for: .normal)
                if trackedSlider !== slider {
                    trackedSlider = slider
                    slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
                }
            }
            updateRail()
        }

        @objc private func sliderChanged() { updateRail() }

        private func updateRail() {
            let value = CGFloat(trackedSlider?.value ?? AVAudioSession.sharedInstance().outputVolume)
            let clamped = min(max(value, 0), 1)
            let w = clamped > 0 ? max(rail.bounds.height, rail.bounds.width * clamped) : 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillLayer.frame = CGRect(x: 0, y: 0, width: w, height: rail.bounds.height)
            fillLayer.cornerRadius = rail.bounds.height / 2
            CATransaction.commit()
        }
    }
}

private struct AppleMusicControlsTouchObserver: UIViewRepresentable {
    var isEnabled = true
    let onInteractionChange: (Bool) -> Void

    final class ObserverView: UIView, UIGestureRecognizerDelegate {
        var onInteractionChange: ((Bool) -> Void)?
        var isEnabled = true
        private(set) var isTracking = false
        private weak var observedWindow: UIWindow?
        private lazy var observer: UILongPressGestureRecognizer = {
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(touchChanged(_:)))
            gesture.minimumPressDuration = 0
            gesture.allowableMovement = .greatestFiniteMagnitude
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.delegate = self
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            if let window {
                window.addGestureRecognizer(observer)
                observedWindow = window
            }
        }

        func detach() {
            observedWindow?.removeGestureRecognizer(observer)
            observedWindow = nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isEnabled, !isHidden, window != nil else { return false }
            return bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func touchChanged(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                isTracking = true
                onInteractionChange?(true)
            case .ended, .cancelled, .failed:
                guard isTracking else { break }
                isTracking = false
                onInteractionChange?(false)
            default:
                break
            }
        }
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.onInteractionChange = onInteractionChange
        view.isEnabled = isEnabled
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onInteractionChange = onInteractionChange
        view.isEnabled = isEnabled
    }

    static func dismantleUIView(_ view: ObserverView, coordinator: ()) {
        if view.isTracking, let onInteractionChange = view.onInteractionChange {
            DispatchQueue.main.async { onInteractionChange(false) }
        }
        view.onInteractionChange = nil
        view.detach()
    }
}
#endif
