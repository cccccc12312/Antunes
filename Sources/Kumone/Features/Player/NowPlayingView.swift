import SwiftUI

private struct PlayerBackdropInkKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}
extension EnvironmentValues {
    var playerBackdropInk: Color? {
        get { self[PlayerBackdropInkKey.self] }
        set { self[PlayerBackdropInkKey.self] = newValue }
    }
}

/// 全屏播放页滚动时最小化工具栏：底栏上拖实时收缩（高度/透明度跟随
/// 手指位移，歌词/封面同步补位），松手按阈值吸附隐藏或展开；
/// 隐藏后底部留透明把手，下拖实时展开或点按恢复。不拦截歌词滚动、
/// 进度拖动（横向）和顶部下滑关闭。
struct SwipeHideBottomBar: ViewModifier {
    @Binding var hidden: Bool
    @State private var progress: CGFloat = 0
    /// frame 高度只跟吸附终态走：拖动中改 frame 每帧触发布局，掉帧。
    @State private var snapProgress: CGFloat = 0
    @State private var dragStartProgress: CGFloat?
    @State private var dragStartTranslation: CGFloat = 0
    @GestureState private var isDragging = false
    @State private var measuredHeight: CGFloat = 0
    @State private var measuredWidth: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            measuredWidth = proxy.size.width
                            if progress == 0 { measuredHeight = proxy.size.height }
                        }
                        .onChange(of: proxy.size.width) { newWidth in
                            // 隐藏态旋转/切面板宽度变化：旧高度已过期，清零后
                            // frame 暂放自然高度重新量一帧再收回，避免恢复时裁切。
                            guard abs(newWidth - measuredWidth) > 0.5 else { return }
                            measuredWidth = newWidth
                            if progress > 0 { measuredHeight = 0 }
                        }
                        .onChange(of: proxy.size.height) { newHeight in
                            // 展开态记录自然高度；measuredHeight==0 是重测帧，
                            // 此时 frame 为自然高度，量到的就是新自然高度。
                            if progress == 0 || measuredHeight == 0 {
                                measuredHeight = newHeight
                            }
                        }
                }
            }
            // 收缩成小胶囊保留（高度留 30%），不完全隐藏。
            .frame(height: measuredHeight > 0 ? measuredHeight * (1 - 0.7 * snapProgress) : nil)
            .scaleEffect(1 - 0.18 * progress, anchor: .bottom)
            .opacity(1 - 0.08 * progress)
            .animation(nil, value: progress)
            .clipped()
            .allowsHitTesting(progress < 0.5)
            .accessibilityHidden(progress > 0.5)
            .simultaneousGesture(dragGesture)
            .overlay(alignment: .bottom) {
                if progress > 0.5 {
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 64)
                        .contentShape(Rectangle())
                        .onTapGesture { snap(hidden: false) }
                        .gesture(dragGesture)
                        .accessibilityLabel("显示播放控制")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { snap(hidden: false) }
                }
            }
            .onAppear { progress = hidden ? 1 : 0; snapProgress = progress }
            .onChange(of: dynamicTypeSize) { _ in
                if progress > 0 { measuredHeight = 0 }
            }
            .onChange(of: isDragging) { dragging in
                // 手势被系统取消时 onEnded 不来，GestureState 复位兜底吸附，
                // 避免 dragStartProgress 残留导致下次拖动跳变。
                guard !dragging else { return }
                DispatchQueue.main.async {
                    guard dragStartProgress != nil else { return }
                    dragStartProgress = nil
                    snap(hidden: progress > 0.5)
                }
            }
            .onChange(of: hidden) { newValue in
                // 外部重置（关全屏页）时同步进度。
                if dragStartProgress == nil {
                    progress = newValue ? 1 : 0
                    snapProgress = progress
                }
            }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($isDragging) { _, state, _ in if !state { state = true } }
            .onChanged { value in
                // 起点在首次 onChanged 就记（含横向阶段），方向守卫迟到
                // 通过时用相对位移，避免先横后纵时进度跳变。
                if dragStartProgress == nil {
                    dragStartProgress = progress
                    dragStartTranslation = value.translation.height
                }
                let dy = value.translation.height - dragStartTranslation
                guard abs(value.translation.height) > abs(value.translation.width) * 1.5 else { return }
                let start = dragStartProgress ?? progress
                // 110pt 位移走满程：上拖收缩，下拖展开，实时跟随。
                let raw = min(1, max(0, start - dy / 110))
                let next = (raw * 220).rounded() / 220
                guard next != progress else { return }
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { progress = next }
            }
            .onEnded { value in
                dragStartProgress = nil
                let predicted = value.predictedEndTranslation.height
                let hide = progress > 0.5 || predicted < -120
                snap(hidden: hide && predicted < 120)
            }
    }

    private func snap(hidden newValue: Bool) {
        // 松手同步 spring 吸附（拖动段无隐式动画，不再双轨冲突）。
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            progress = newValue ? 1 : 0
            snapProgress = progress
        }
        hidden = newValue
    }
}

extension View {
    func swipeHideBottomBar(hidden: Binding<Bool>) -> some View {
        modifier(SwipeHideBottomBar(hidden: hidden))
    }
}

/// Immersive full-window now-playing page: artwork-tinted gradient backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingDragAction) private var dismissNowPlayingDragAction
    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @Environment(\.playerMotionDegraded) private var motionDegraded
    #endif

    #if os(iOS)
    var backgroundColorScheme: ColorScheme = .dark
    @AppStorage("player.artworkFlow") private var artworkFlow = true
    @State private var loadedArtwork = CachedImageState()
    @StateObject private var motionCover = MotionCoverModel()
    @State private var lyricBackdropLightness = 0.0
    // Sample the cover once, not every animation frame. The static gradient is dark.
    private var backdropInk: Color {
        let gain = backgroundColorScheme == .dark ? 0.73 : 0.98
        return artworkFlow && lyricBackdropLightness * gain > 0.50 ? .black : .white
    }
    private static func artworkLightness(_ image: PlatformImage) -> Double {
        guard let cg = image.cgImageRef else { return 0 }
        var pixels = [UInt8](repeating: 0, count: 12 * 12 * 4)
        return pixels.withUnsafeMutableBytes { bytes -> Double in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: 12, height: 12,
                    bitsPerComponent: 8, bytesPerRow: 48, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return 0 }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 12, height: 12))
            var total = 0.0
            for i in stride(from: 0, to: bytes.count, by: 4) {
                total += Double(bytes[i]) * 0.299 + Double(bytes[i+1]) * 0.587 + Double(bytes[i+2]) * 0.114
            }
            return total / (144 * 255)
        }
    }
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    #endif
    @State private var showLyricsOnMobile = UserDefaults.standard.bool(forKey: "player.nowPlayingShowsLyrics")
    @State private var showQueueOnMobile = false
    /// Lyrics or comments in the regular page's right column (macOS, iPad).
    @State private var regularColumnPage = RegularColumnPage.lyrics
    /// 「播放时收起操控栏」的收起态与活动代次：3 秒没有操作就把上一首/播放/下一首那排收起来。
    /// 放在平台守卫外面，`immersiveControls` 在两端都要能编译。
    @State private var transportCollapsed = false
    @State private var controlsActivityGeneration = 0
    /// 全屏播放页上滑隐藏底部控制条（下滑/点底部把手恢复），与自动收起互不影响。
    @State private var bottomControlsSwipeHidden = false
    #if os(iOS)
    @State private var showSoundEffects = false
    /// Held here rather than by the controls so the panel can sit above the
    /// whole page, with a catcher that closes it on a tap anywhere else.
    @State private var showsVolumeControl = false
    /// 底部「评论区」按钮弹出的评论面板。
    @State private var bottomCommentsTrack: Track?
    @State private var suppressLyricsTapUntil = Date.distantPast
    #endif

    var body: some View {
        GeometryReader { geo in
            #if os(iOS)
            let isCompact = geo.size.width < 720 && geo.size.width <= geo.size.height
            #else
            let isCompact = geo.size.width < 720
            #endif
            ZStack {
                backdrop(isCompact: isCompact)

                #if os(macOS)
                landscapeImmersiveLayout(size: geo.size)
                #else
                if isCompact {
                    compactLayout(size: geo.size)
                } else if geo.size.width > geo.size.height {
                    iosLandscapeLayout(size: geo.size)
                } else {
                    switch settings.landscapeNowPlayingStyle {
                    case .classic:
                        regularLayout(size: geo.size)
                    case .immersive:
                        landscapeImmersiveLayout(size: geo.size)
                    }
                }
                #endif
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            #if os(iOS)
            .environment(\.playerBackdropInk, showsMotionCover(isCompact: isCompact) ? .white : backdropInk)
            .overlayPreferenceValue(CompactVolumeButtonAnchorKey.self) { anchor in
                volumeLayer(buttonAnchor: anchor)
            }
            #endif
            #if os(macOS)
            .overlay(alignment: .topTrailing) {
                // Toward the top-trailing corner, level with the window
                // buttons (#128): a 36pt bubble whose center matches the 14pt
                // traffic lights (y 19…33 inside the 52pt titlebar). Clear of
                // the leading corner, where the sidebar toggle sits on the
                // page below.
                collapseButton(diameter: 36, glyphSize: 14)
                    .padding(.top, 8)
                    .padding(.trailing, 24)
            }
            #else
            .overlay(alignment: .topLeading) {
                if geo.size.width <= geo.size.height, showsClassicChrome(isCompact: isCompact) {
                    collapseButton(diameter: 36, glyphSize: 14)
                        .padding(.top, 20)
                        .padding(.leading, 20)
                }
            }
            #endif
            .overlay(alignment: .topTrailing) {
                if isCompact, showsClassicChrome(isCompact: isCompact) {
                    HStack(spacing: 8) {
                        #if os(iOS)
                        SoundEffectsButton(
                            action: { showSoundEffects = true },
                            diameter: 36,
                            glyphSize: 14
                        )
                        #endif

                        Button {
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile.toggle()
                            }
                        } label: {
                            Image(systemName: showLyricsOnMobile ? "music.note" : "quote.bubble")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(showLyricsOnMobile ? Theme.accent : .white.opacity(0.85))
                                .frame(width: 36, height: 36)
                                .background(.white.opacity(0.12), in: Circle())
                        }
                        .buttonStyle(.pressable)
                    }
                    .padding(.top, 20)
                    .padding(.trailing, 20)
                }
            }
        }
        #if os(macOS)
        // The window toolbar is hidden while this page is up, but SwiftUI keeps
        // reserving its safe area, which pushed the whole immersive layout —
        // close button included — a toolbar's height down from the window top.
        // iOS keeps its safe area: there the inset is the status bar / notch.
        .ignoresSafeArea()
        #endif
        #if os(iOS)
        .modifier(RepeatCountPresenter())
        .preferredColorScheme(legacyPlayerOverlay ? nil : .dark)
        #else
        .preferredColorScheme(.dark)
        #endif
        #if os(iOS)
        .soundEffectsPresentation(
            isPresented: $showSoundEffects,
            settings: settings
        )
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { onOpenDestination(.downloaded) },
            enabled: player.showNowPlaying && !showQueueOnMobile))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying && !showQueueOnMobile))
        .sheet(isPresented: $showQueueOnMobile) {
            IOSPlaybackQueueView()
                .modifier(OfflinePlaybackAlert(player: player, onDownloads: {
                    showQueueOnMobile = false
                    onOpenDestination(.downloaded)
                }))
                .modifier(MeteredDownloadAlert())
        }
        #endif
        #if os(iOS)
        .task(id: currentArtworkURL) {
            await loadArtwork()
        }
        .task(id: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled,
                                     presented: player.showNowPlaying)) {
            guard player.showNowPlaying else { return }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        #endif
        #if os(iOS)
        .onAppear {
            showQueueOnMobile = false
        }
        .onChange(of: player.showNowPlaying) { shown in
            if !shown { bottomControlsSwipeHidden = false }
        }
        .onChange(of: settings.nowPlayingMode) { _ in
            showQueueOnMobile = false
        }
        .onChange(of: showLyricsOnMobile) { shown in
            UserDefaults.standard.set(shown, forKey: "player.nowPlayingShowsLyrics")
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func showsClassicChrome(isCompact: Bool) -> Bool {
        #if os(iOS)
        return !isCompact || settings.nowPlayingMode == .classic
        #else
        return true
        #endif
    }

    /// Collapse back to the browse UI. Shared by both platforms so the macOS
    /// layout can park it beside the window buttons (#128).
    private func collapseButton(diameter: CGFloat, glyphSize: CGFloat) -> some View {
        Button {
            close()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: diameter, height: diameter)
                .background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        artworkImage == nil ? .fallback : loadedArtworkColors
        #endif
    }

    @ViewBuilder private func backdrop(isCompact: Bool) -> some View {
        #if os(iOS)
        let immersive = showsMotionCover(isCompact: isCompact)
        if artworkFlow {
            PlayerFlowArtwork(key: player.currentTrack?.album.picUrl, preview: artworkImage,
                              colors: colors, playing: player.isPlaying && !immersive && !motionDegraded)
                .environment(\.colorScheme, backgroundColorScheme)
                .background(ArtworkRotationObserver().allowsHitTesting(false))
                .overlay { motionCoverLayer(isCompact: isCompact, immersive: immersive) }
                .animation(.easeInOut(duration: 0.45), value: motionCover.cover)
        } else {
            staticBackdrop
                .overlay { motionCoverLayer(isCompact: isCompact, immersive: immersive) }
                .animation(.easeInOut(duration: 0.45), value: motionCover.cover)
        }
        #else
        staticBackdrop
        #endif
    }

    #if os(iOS)
    private struct MotionCoverRequest: Equatable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && settings.motionCoverEnabled && !reducePlayerMotion
    }

    private func showsMotionCover(isCompact: Bool) -> Bool {
        motionCover.isReady(for: player.currentTrack) && !showLyricsOnMobile && isCompact && settings.nowPlayingMode != .vinyl
    }

    @ViewBuilder
    private func motionCoverLayer(isCompact: Bool, immersive: Bool) -> some View {
        if let cover = motionCover.cover, isCompact && settings.nowPlayingMode != .vinyl {
            NowPlayingMotionCover(cover: cover, playing: immersive && player.isPlaying && player.showNowPlaying && !motionDegraded,
                                  onReady: { motionCover.markReady(cover) })
                .opacity(immersive ? 1 : 0)
                .animation(.easeInOut(duration: 0.45), value: immersive)
                .id(cover.url)
                .transition(.opacity)
        }
    }
    #endif

    private var staticBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [colors.primary, colors.secondary],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [.white.opacity(0.12), .clear],
                center: .topLeading, startRadius: 0, endRadius: 700
            )
            LinearGradient(
                colors: [.clear, .black.opacity(0.35)],
                startPoint: .top, endPoint: .bottom
            )
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.8), value: colors)
    }

    #if os(iOS)
    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1200)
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
    #endif

    // MARK: - Layouts

    private func regularLayout(size: CGSize) -> some View {
        // Everything below the artwork needs ~300pt; shrink the artwork on
        // short displays (iPhone landscape) instead of clipping it.
        let artworkSize = max(120, min(340, size.width * 0.32, size.height - 300))
        // Cap the two-column band and centre it. Spreading each column to
        // `.infinity` across an ultra-wide display (iPad landscape, ~1368pt)
        // left the left column's content floating in an oversized half and a
        // wide blank gutter on the right (#62).
        let maxBandWidth: CGFloat = hasRegularRightColumn ? 1040 : 560
        return HStack(spacing: 0) {
            leftColumn(artworkSize: artworkSize)
                .frame(maxWidth: .infinity)
            if hasRegularRightColumn {
                regularRightColumn
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: maxBandWidth)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 48)
        .padding(.vertical, size.height < 500 ? 24 : 40)
    }

    #if os(iOS)
    private var landscapeAlbumAction: (() -> Void)? {
        guard settings.openAlbumOnArtworkClick, let track = player.currentTrack,
              track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty else { return nil }
        return { onOpenDestination(track.albumDestination) }
    }

    private func iosLandscapeLayout(size: CGSize) -> some View {
        let count = settings.playerBottomActions.filter { $0 != .lyrics }.count
        return LandscapePlayerColumns(size: size, image: artworkImage, openAlbum: landscapeAlbumAction,
                                      actionCount: count,
                                      controlsOnLeading: settings.lyricsAlignment == .right) { width in
            CompactTrackHeader(showsExpandedArtwork: false, onOpenDestination: onOpenDestination,
                               onOpenSoundEffects: { showSoundEffects = true },
                               hidesArtworkSlot: true, landscape: true)
                .frame(width: width)
        } actions: { panel, spacing in
            CompactSecondaryControls(
                showsVolumeControl: $showsVolumeControl,
                showsLyrics: true, showsQueue: panel.wrappedValue == .queue,
                onToggleLyrics: {}, onToggleQueue: {
                    panel.wrappedValue = panel.wrappedValue == .queue ? .lyrics : .queue
                }, onOpenComments: {
                    panel.wrappedValue = panel.wrappedValue == .comments ? .lyrics : .comments
                }, onOpenSoundEffects: { showSoundEffects = true },
                landscapeSpacing: spacing, showsComments: panel.wrappedValue == .comments
            )
        } lyrics: { height in
            lyricsScroll(topInset: height * 0.4, bottomInset: height * 0.4, horizontalPadding: 4)
        }
    }
    #endif

    /// Reference layout: cover and transport at left, lyrics or comments at right.
    private func landscapeImmersiveLayout(size: CGSize) -> some View {
        let gap = min(26, max(12, size.height * 0.06))
        let side = min(48, max(24, size.width * 0.05))
        let artworkSize = min(168, max(68, size.height * 0.26))
        // Reduce the downward offset on short screens to leave room at the bottom.
        let controlsOffset = min(14, max(0, (size.height - 260) / 5))
        let lyricInset = max(42, size.height * 0.4)
        return HStack(spacing: side) {
            VStack(spacing: gap) {
                artworkView(size: artworkSize)
                    .scaleEffect(1.08)
                VStack(spacing: gap) {
                    trackMetaView
                    VStack(spacing: 14) {
                        NowPlayingScrubber()
                        landscapeTransportRow
                    }
                    .swipeHideBottomBar(hidden: $bottomControlsSwipeHidden)
                }
                .offset(y: controlsOffset)
            }
            .frame(maxWidth: 380)
            .frame(maxWidth: .infinity)

            Group {
                if regularColumnPage == .comments, let track = commentsTrack {
                    RegularCommentsPanel(track: track)
                        .id(track.id)
                } else {
                    lyricsScroll(topInset: lyricInset, bottomInset: lyricInset, horizontalPadding: 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: 1040)
        .padding(.horizontal, side)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var landscapeTransportRow: some View {
        let showsComments = regularColumnPage == .comments && commentsTrack != nil
        return HStack(spacing: 0) {
            Group {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track)
                    favoriteCircleButton(track: track, liked: liked, size: 15)
                    .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                } else {
                    Color.clear.frame(width: 40, height: 40)
                }
            }
            .frame(maxWidth: .infinity)

            #if os(iOS)
            let showFavoriteLeft = player.isFMMode || player.isStyleRadioMode
            #else
            let showFavoriteLeft = player.isFMMode
            #endif
            if showFavoriteLeft {
                Group {
                    if let track = player.currentTrack {
                        let liked = account.isLiked(track)
                        favoriteCircleButton(track: track, liked: liked, size: 16)
                            .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    } else {
                        Image(systemName: "heart")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.white.opacity(0.35))
                            .frame(width: 40, height: 40)
                            .background(.white.opacity(0.1), in: Circle())
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                circleButton(icon: "backward.fill", size: 16) { player.previous() }
                    .accessibilityLabel("上一首")
                    .frame(maxWidth: .infinity)
            }
            playPauseButton()
                .frame(maxWidth: .infinity)
            circleButton(icon: "forward.fill", size: 16) { player.next() }
                .accessibilityLabel("下一首")
                .frame(maxWidth: .infinity)

            circleButton(icon: showsComments ? "quote.bubble" : "text.bubble",
                         size: 16, tint: showsComments ? Theme.accent : nil) {
                regularColumnPage = showsComments ? .lyrics : .comments
            }
            .disabled(commentsTrack == nil)
            .accessibilityLabel(showsComments ? "显示歌词" : "显示评论")
            .accessibilityAddTraits(showsComments ? .isSelected : [])
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("landscapeTransportRow")
    }

    @ViewBuilder
    private func compactLayout(size: CGSize) -> some View {
        #if os(iOS)
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        case .classic:
            classicCompactLayout(size: size)
        case .immersive:
            immersiveCompactLayout(size: size)
        case .minimal:
            minimalCompactLayout(size: size)
        }
        #else
        switch settings.nowPlayingMode {
        case .vinyl:
            vinylCompactLayout(size: size)
        default:
            classicCompactLayout(size: size)
        }
        #endif
    }

    private func vinylCompactLayout(size: CGSize) -> some View {
        let discDimension = min(size.width - 64, size.height * 0.42, 320)
        let showsVinyl = !showLyricsOnMobile

        return VStack(spacing: 0) {
            #if os(iOS)
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsVinyl,
                onOpenDestination: onOpenDestination,
                onOpenSoundEffects: { showSoundEffects = true },
                onToggleVolume: { showsVolumeControl.toggle() }
            )
                .padding(.bottom, 10)
            #else
            Spacer().frame(height: 30)
            trackMetaView
                .padding(.bottom, 10)
            #endif

            ZStack {
                if showsVinyl {
                    VStack(spacing: 12) {
                        Spacer(minLength: 4)

                        VinylTurntableView(
                            artworkImage: artworkImage,
                            isPlaying: player.isPlaying,
                            trackId: player.currentTrack?.id,
                            size: discDimension,
                            onTap: {
                                withAnimation(AppAnimation.standard) {
                                    showLyricsOnMobile = true
                                }
                            },
                            onNextTrack: {
                                player.next()
                            },
                            onPreviousTrack: {
                                player.previous()
                            }
                        )
                        .accessibilityIdentifier("vinylTurntable")

                        MiniLyricsView(onOpen: {
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = true
                            }
                        })
                        .frame(maxWidth: .infinity, maxHeight: 70)

                        Spacer(minLength: 0)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                } else {
                    #if os(iOS)
                    NowPlayingLyricsPager(isShown: true, horizontalInset: 32, suppressLyricsTapUntil: $suppressLyricsTapUntil) {
                        IOSImmersiveLyricsColumn()
                            .contentShape(Rectangle())
                            .onTapGesture { handleImmersiveLyricsTap() }
                            .simultaneousGesture(
                                TapGesture().onEnded {
                                    guard transportCollapsed, settings.hideTransportWhilePlaying else { return }
                                    registerControlsActivity()
                                }
                            )
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 12).onEnded { value in
                                    guard transportCollapsed, settings.hideTransportWhilePlaying else { return }
                                    let dy = value.translation.height
                                    // 收起态下滑才把操控栏叫回来：上滑是往后面的词看，属于看歌词本身。
                                    guard dy > 12, abs(dy) > abs(value.translation.width) else { return }
                                    registerControlsActivity()
                                }
                            )
                    }
                    .transition(.opacity.combined(with: .scale(scale: 1.05)))
                    #else
                    lyricsColumn
                        .contentShape(Rectangle())
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            withAnimation(AppAnimation.standard) {
                                showLyricsOnMobile = false
                            }
                        }
                        .transition(.opacity.combined(with: .scale(scale: 1.05)))
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            #if os(iOS)
            immersiveControls
            #else
            VStack(spacing: 12) {
                NowPlayingScrubber()
                    .padding(.horizontal, 24)
                controls()
            }
            .padding(.bottom, 24)
            #endif
        }
        .frame(width: max(size.width - 64, 0))
        .padding(.horizontal, 32)
    }

    private func classicCompactLayout(size: CGSize) -> some View {
        let artworkDim = min(size.width - 64, size.height * 0.38, 300)
        return VStack(spacing: 20) {
            Spacer().frame(height: 44)
            if showLyricsOnMobile {
                #if os(iOS)
                NowPlayingLyricsPager(isShown: true, horizontalInset: 16, suppressLyricsTapUntil: $suppressLyricsTapUntil) {
                    lyricsColumn
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
                #else
                lyricsColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                #endif
            } else {
                VStack(spacing: 20) {
                    #if os(iOS)
                    let hidesStillForMotion = motionCover.isReady(for: player.currentTrack)
                    artworkView(size: artworkDim)
                        .opacity(hidesStillForMotion ? 0 : 1)
                        .animation(.easeInOut(duration: 0.45), value: hidesStillForMotion)
                    #else
                    artworkView(size: artworkDim)
                    #endif
                    trackMetaView
                    MiniLyricsView {
                        withAnimation(AppAnimation.standard) {
                            showLyricsOnMobile = true
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .transition(.opacity)
            }
            VStack(spacing: 12) {
                NowPlayingScrubber()
                    .padding(.horizontal, 24)
                controls()
            }
            .padding(.bottom, 24)
            .swipeHideBottomBar(hidden: $bottomControlsSwipeHidden)
        }
        .padding(.horizontal, 16)
    }

    #if os(iOS)
    private func immersiveCompactLayout(size: CGSize) -> some View {
        // 对齐 Apple Music 播放器封面大小（略小一点以自适应留出三行歌词空间，不改变进度条及以下高度）。
        let artworkDimension = max(160, min(size.width - 56, size.height * 0.40, 336))
        let showsExpandedArtwork = !showLyricsOnMobile
        let motionReady = motionCover.isReady(for: player.currentTrack)
        let showsMotionArtwork = showsExpandedArtwork && motionReady
        let transitionCurve = Animation.timingCurve(0.22, 1, 0.36, 1, duration: 0.42)

        return VStack(spacing: 0) {
            Color.clear.frame(
                height: NowPlayingPresentationMetrics.immersiveHeaderTopInset
            )

            CompactTrackHeader(
                showsExpandedArtwork: showsExpandedArtwork,
                onOpenDestination: onOpenDestination,
                onTapArtwork: collapseImmersiveArtwork,
                onOpenSoundEffects: { showSoundEffects = true },
                onToggleVolume: { showsVolumeControl.toggle() }
            )
            .opacity(showsMotionArtwork ? 0 : 1)
            .frame(height: showsMotionArtwork ? 0 : nil)
            .clipped()
            .allowsHitTesting(!showsMotionArtwork)
            .accessibilityHidden(showsMotionArtwork)
            .padding(.bottom, showLyricsOnMobile ? 14 : 0)

            ZStack {
                immersiveArtworkContent(
                    artworkDimension: artworkDimension,
                    showsMotionArtwork: showsMotionArtwork
                )
                    .opacity(showsExpandedArtwork ? 1 : 0)
                    .allowsHitTesting(showsExpandedArtwork)
                    .accessibilityHidden(!showsExpandedArtwork)

                NowPlayingLyricsPager(isShown: showLyricsOnMobile, horizontalInset: 32, suppressLyricsTapUntil: $suppressLyricsTapUntil) {
                    IOSImmersiveLyricsColumn(isVisible: showLyricsOnMobile)
                        .contentShape(Rectangle())
                        .onTapGesture { handleImmersiveLyricsTap() }
                        // 歌词是 ScrollView，轻点常常被判成滚动准备而丢掉；收起态下
                        // 再并行挂一次点按，只负责把操控栏叫回来。
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                guard transportCollapsed, settings.hideTransportWhilePlaying else { return }
                                registerControlsActivity()
                            }
                        )
                        // 收起态：向下拨（回看前面的词）才把操控栏叫回来；
                        // 向上拨是往后面的词看，属于看歌词本身，不打断。
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 12).onEnded { value in
                                guard transportCollapsed, settings.hideTransportWhilePlaying else { return }
                                let dy = value.translation.height
                                guard dy > 12, abs(dy) > abs(value.translation.width) else { return }
                                registerControlsActivity()
                            }
                        )
                }
                .offset(y: showLyricsOnMobile || !motionReady ? 0 : 14)
                .opacity(showLyricsOnMobile ? 1 : 0)
                .allowsHitTesting(showLyricsOnMobile)
                .accessibilityHidden(!showLyricsOnMobile)
                .overlay(alignment: .bottom) {
                    if showLyricsOnMobile && !transportCollapsed {
                        LyricsQuickDisplayToggles()
                            .padding(.bottom, 6)
                            .transition(.opacity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showsMotionArtwork {
                CompactTrackHeader(
                    showsExpandedArtwork: true,
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true },
                    onToggleVolume: { showsVolumeControl.toggle() },
                    hidesArtworkSlot: true
                )
                .padding(.top, 8)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .offset(y: 10)))
            }

            immersiveControls
        }
        .animation(transitionCurve, value: showsMotionArtwork)
        .frame(width: max(size.width - 64, 0))
        .padding(.horizontal, 32)
        .overlayPreferenceValue(ImmersiveArtworkFramePreferenceKey.self) { frames in
            GeometryReader { proxy in
                if let compactAnchor = frames[.compact],
                   let expandedAnchor = frames[.expanded] {
                    let compactFrame = proxy[compactAnchor]
                    let expandedFrame = proxy[expandedAnchor]
                    let usesExpandedFrame = showsExpandedArtwork && !motionReady
                    let targetFrame = usesExpandedFrame ? expandedFrame : compactFrame
                    let targetCenterX = usesExpandedFrame
                        ? size.width / 2
                        : compactFrame.midX

                    immersiveArtworkSurface(isExpanded: usesExpandedFrame)
                        .frame(width: targetFrame.width, height: targetFrame.height)
                        .position(x: targetCenterX, y: targetFrame.midY)
                        .opacity(showsExpandedArtwork && motionReady ? 0 : 1)
                        .animation(transitionCurve, value: showsExpandedArtwork && motionReady)
                        .accessibilityIdentifier("immersiveArtwork")
                }
            }
            .allowsHitTesting(false)
        }
    }

    /// The volume panel, above the button that opened it, over a clear
    /// catcher that covers the page: a tap anywhere else only closes it.
    @ViewBuilder
    private func volumeLayer(buttonAnchor: Anchor<CGRect>?) -> some View {
        if let buttonAnchor {
            GeometryReader { proxy in
                let button = proxy[buttonAnchor]
                ZStack(alignment: .topLeading) {
                    if showsVolumeControl {
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .onTapGesture {
                                AppTouchFeedback.perform()
                                closeVolumeControl()
                            }
                            .accessibilityHidden(true)
                    }

                    Color.clear
                        .frame(width: button.width, height: button.height)
                        .overlay(alignment: .bottom) {
                            if showsVolumeControl {
                                CompactVolumePopover()
                                    .offset(y: -button.height)
                                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
                            }
                        }
                        .position(x: button.midX, y: button.midY)
                }
            }
        }
    }

    private func closeVolumeControl() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            showsVolumeControl = false
        }
    }

    private var immersiveControls: some View {
        collapsingControls {
            immersiveControlsContent
                .padding(.top, showLyricsOnMobile ? 14 : 0)
                .padding(.bottom, 10)
        }
        .swipeHideBottomBar(hidden: $bottomControlsSwipeHidden)
        .accessibilityIdentifier("immersiveControls")
        // 收起后这一片空白仍然能点：一碰就展开，并重新开始计时。
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if transportCollapsed { AppTouchFeedback.perform() }
            registerControlsActivity()
        })
        .task(id: controlsActivityGeneration) {
            guard settings.hideTransportWhilePlaying, player.isPlaying, showLyricsOnMobile,
                  !transportCollapsed else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, showLyricsOnMobile, player.isPlaying else { return }
            // 自动收起前先清上滑隐藏，只留一套隐藏状态。
            bottomControlsSwipeHidden = false
            withAnimation(controlsAnimation) { transportCollapsed = true }
        }
        .onChange(of: player.isPlaying) { _ in registerControlsActivity() }
        .onChange(of: player.currentTrack?.id) { _ in restartControlsIdleTimer() }
        .onChange(of: showLyricsOnMobile) { shown in
            if shown { restartControlsIdleTimer() } else { registerControlsActivity() }
        }
        .onChange(of: settings.hideTransportWhilePlaying) { on in
            if on { restartControlsIdleTimer() } else { registerControlsActivity() }
        }
        #if os(iOS)
        .sheet(item: $bottomCommentsTrack) { track in
            SongCommentsView(track: track)
        }
        #endif
    }

    private var immersiveControlsContent: some View {
        VStack(spacing: 17) {
            NowPlayingScrubber()
            CompactTransportControls()
            CompactSecondaryControls(
                showsVolumeControl: $showsVolumeControl,
                showsLyrics: showLyricsOnMobile,
                showsQueue: showQueueOnMobile,
                onToggleLyrics: toggleImmersiveLyrics,
                onToggleQueue: toggleImmersiveQueue,
                onOpenComments: { bottomCommentsTrack = player.currentTrack },
                onOpenSoundEffects: { showSoundEffects = true }
            )
        }
    }

    /// 歌词页自然播放时收起的整块操控区：进度、播放键、音量、底栏一起藏起来，
    /// 高度收到 0，歌词铺到底；点歌词或空白又把它带回来。
    private func collapsingControls<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(height: transportCollapsed ? 0 : nil)
            .opacity(transportCollapsed ? 0 : 1)
            .clipped()
            .allowsHitTesting(!transportCollapsed)
            .accessibilityHidden(transportCollapsed)
            // 收起后整块高度是 0，外层 `contentShape` 的命中区也跟着变成 0，
            // 手指落在原来操控栏的位置时什么都没接住。这里补一条从
            // 这块 0 高度视图向上溢出的透明把手：不占布局、不进歌词的滚动视图，
            // 点一下或上滑就能把操控栏叫回来。
            .overlay(alignment: .bottom) {
                if transportCollapsed {
                    collapsedControlsHandle
                }
            }
    }

    /// 收起态露出的一条透明把手，只负责把操控栏叫回来。
    private var collapsedControlsHandle: some View {
        Color.clear
            .frame(height: Self.collapsedControlsHandleHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                if transportCollapsed { AppTouchFeedback.perform() }
                registerControlsActivity()
            }
            .gesture(
                DragGesture(minimumDistance: 12).onEnded { value in
                    // 只认下滑：上滑留给歌词自己滚，横滑留给翻到评论页。
                    guard value.translation.height > 12,
                          abs(value.translation.height) > abs(value.translation.width) else { return }
                    registerControlsActivity()
                }
            )
            .accessibilityIdentifier("collapsedControlsHandle")
            .accessibilityLabel("显示播放控制")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { registerControlsActivity() }
    }

    /// 收起态把手上探进歌词区的高度。
    private static let collapsedControlsHandleHeight: CGFloat = 64

    /// 点歌词：收起状态下先把操控区拿回来，展开状态下才回封面。
    private func handleImmersiveLyricsTap() {
        guard Date() >= suppressLyricsTapUntil else { return }
        if transportCollapsed || showLyricsOnMobile { AppTouchFeedback.perform() }
        if transportCollapsed && settings.hideTransportWhilePlaying {
            registerControlsActivity()
            return
        }
        withAnimation(ImmersiveArtworkTransition.animation) {
            showLyricsOnMobile = false
        }
    }

    /// 有操作：立刻展开，并重新开始 3 秒计时。
    private func registerControlsActivity() {
        controlsActivityGeneration &+= 1
        // 恢复操作同时清掉上滑隐藏，避免两套隐藏叠加后把手无命中。
        if bottomControlsSwipeHidden { bottomControlsSwipeHidden = false }
        guard transportCollapsed else { return }
        withAnimation(controlsAnimation) { transportCollapsed = false }
    }

    /// 操控区收起/展开的高度动画。用和歌词归中同一条缓出曲线，两端观感一致，
    /// 也不会像 spring 那样把高度顶出一点再回弹。
    private var controlsAnimation: Animation {
        .timingCurve(0.22, 1, 0.36, 1, duration: 0.34)
    }

    /// 只重启计时，不把已经收起来的那排拉回来（切歌、进歌词页时用）。
    private func restartControlsIdleTimer() {
        controlsActivityGeneration &+= 1
    }

    private func immersiveArtworkContent(artworkDimension: CGFloat, showsMotionArtwork: Bool = false) -> some View {
        VStack(spacing: 0) {
            if !showsMotionArtwork {
                Spacer(minLength: 0)
            }
            Color.clear
                .frame(width: artworkDimension, height: artworkDimension)
                .anchorPreference(
                    key: ImmersiveArtworkFramePreferenceKey.self,
                    value: .bounds
                ) { [.expanded: $0] }
                .overlay(alignment: .bottom) {
                    if !showsMotionArtwork, motionCoverEnabled, case .downloading(let fraction) = motionCover.loadProgress {
                        motionCoverProgressView(fraction, maxWidth: min(artworkDimension, 220))
                            .offset(y: 34)
                            .transition(.opacity)
                    }
                }
            if showsMotionArtwork {
                Spacer(minLength: 0)
                MiniLyricsView(
                    isVisible: !showLyricsOnMobile,
                    onOpen: showImmersiveLyrics
                )
                .frame(maxWidth: .infinity, maxHeight: 96)
            } else {
                // 三个等分 Spacer 保证：顶部标题↔放大封面、放大封面↔三行歌词、三行歌词↔进度条 三个间距严格相等；
                // 封面暂停缩放只作用于浮层 scaleEffect，不改变占位高度，三行歌词纹丝不动。
                Spacer(minLength: 0)
                MiniLyricsView(
                    isVisible: !showLyricsOnMobile,
                    onOpen: showImmersiveLyrics
                )
                .frame(height: 96)
                .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func motionCoverProgressView(_ fraction: Double, maxWidth: CGFloat) -> some View {
        let clamped = min(max(fraction, 0), 1)
        HStack(spacing: 8) {
            ProgressView(value: clamped, total: 1)
                .progressViewStyle(.linear)
                .tint(.white.opacity(0.9))
                .frame(width: min(max(maxWidth - 88, 72), 132))
            Text("动态封面 \(Int((clamped * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.78))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.white.opacity(0.1), in: Capsule())
    }

    private func immersiveArtworkSurface(isExpanded: Bool) -> some View {
        Group {
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(isExpanded ? 0.06 : 0.1))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: isExpanded ? 48 : 18, weight: .light))
                            .foregroundStyle(.white.opacity(isExpanded ? 0.3 : 0.45))
                    }
            }
        }
        .clipShape(
            RoundedRectangle(
                cornerRadius: isExpanded ? 18 : 12,
                style: .continuous
            )
        )
        .scaleEffect(isExpanded && !player.isPlaying ? 0.74 : 1.0)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: player.isPlaying)
        .shadow(
            color: .black.opacity(isExpanded ? 0.45 : 0.22),
            radius: isExpanded ? 36 : 10,
            y: isExpanded ? 18 : 4
        )
    }

    private func toggleImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) { showLyricsOnMobile.toggle() }
    }

    private func showImmersiveLyrics() {
        withAnimation(ImmersiveArtworkTransition.animation) { showLyricsOnMobile = true }
    }

    private func collapseImmersiveArtwork() {
        guard showLyricsOnMobile else { return }
        withAnimation(ImmersiveArtworkTransition.animation) { showLyricsOnMobile = false }
    }

    private func toggleImmersiveQueue() {
        showQueueOnMobile = true
    }

    private func minimalCompactLayout(size: CGSize) -> some View {
        let contentWidth = max(size.width - 64, 0)
        let artworkDimension = min(contentWidth, size.height * 0.52, 378)

        return VStack(spacing: 0) {
            ZStack(alignment: .top) {
                Color.clear
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true },
                    metadataOnly: true
                )
                    .padding(.top, NowPlayingPresentationMetrics.immersiveHeaderTopInset)
                    .opacity(showLyricsOnMobile ? 1 : 0)
                    .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(height: 90)

            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)

                artworkView(size: artworkDimension)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleMinimalLyrics)
                    .accessibilityIdentifier("immersiveArtwork")
                    .accessibilityLabel("显示歌词")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { toggleMinimalLyrics() }
                    .opacity(showLyricsOnMobile || motionCover.isReady(for: player.currentTrack) ? 0 : 1)
                    .allowsHitTesting(!showLyricsOnMobile)

                NowPlayingLyricsPager(isShown: showLyricsOnMobile, horizontalInset: 32, suppressLyricsTapUntil: $suppressLyricsTapUntil) {
                    IOSMinimalLyricsColumn {
                        showLyricsOnMobile = false
                    }
                }
                .opacity(showLyricsOnMobile ? 1 : 0)
                .allowsHitTesting(showLyricsOnMobile)
                .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .simultaneousGesture(
                minimalDismissGesture,
                including: showLyricsOnMobile ? .subviews : .all
            )
            .padding(.bottom, 20)

            minimalControls
        }
        .frame(width: contentWidth)
        .padding(.horizontal, 32)
        .padding(.bottom, 32)
        .animation(.easeInOut(duration: 0.22), value: showLyricsOnMobile)
    }

    private var minimalControls: some View {
        VStack(spacing: 22) {
            ZStack {
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true }
                )
                    .opacity(showLyricsOnMobile ? 0 : 1)
                    .allowsHitTesting(!showLyricsOnMobile)
                    .accessibilityHidden(showLyricsOnMobile)
                MinimalTrackInfoRow(
                    onOpenDestination: onOpenDestination,
                    onOpenSoundEffects: { showSoundEffects = true },
                    actionsOnly: true
                )
                    .opacity(showLyricsOnMobile ? 1 : 0)
                    .allowsHitTesting(showLyricsOnMobile)
                    .accessibilityHidden(!showLyricsOnMobile)
            }
            .frame(height: 44)
            NowPlayingScrubber()
                .padding(.horizontal, 2)
                .padding(.top, 16)
            MinimalTransportControls(showQueue: $showQueueOnMobile)
                .padding(.horizontal, 2)
        }
        .swipeHideBottomBar(hidden: $bottomControlsSwipeHidden)
        .accessibilityIdentifier("immersiveControls")
    }

    private func toggleMinimalLyrics() {
        guard showLyricsOnMobile || player.lyrics?.isEmpty == false else { return }
        AppTouchFeedback.perform()
        showLyricsOnMobile.toggle()
    }

    private var minimalDismissGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onChanged(isDownward ? translation.height : 0)
            }
            .onEnded { value in
                guard let dismissNowPlayingDragAction else { return }
                let translation = value.translation
                let isDownward = translation.height > 0
                    && abs(translation.height) > abs(translation.width)
                dismissNowPlayingDragAction.onEnded(
                    isDownward ? translation.height : 0,
                    isDownward ? value.predictedEndTranslation.height : 0
                )
            }
    }
    #endif

    // MARK: - Views

    private func artworkView(
        size: CGFloat,
        shadowRadius: CGFloat = 36,
        cornerRadius: CGFloat = 18
    ) -> some View {
        Group {
            if settings.openAlbumOnArtworkClick,
               let track = player.currentTrack, track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty {
                Button {
                    onOpenDestination(track.albumDestination)
                } label: {
                    artworkSurface(size: size, shadowRadius: shadowRadius, cornerRadius: cornerRadius)
                }
                .buttonStyle(.plain)
                .noFocusRing()
                .accessibilityLabel("打开专辑：\(track.album.name)")
            } else {
                artworkSurface(size: size, shadowRadius: shadowRadius, cornerRadius: cornerRadius)
            }
        }
    }

    private func artworkSurface(
        size: CGFloat,
        shadowRadius: CGFloat = 36,
        cornerRadius: CGFloat = 18
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.06))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                )
            if let artworkImage {
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: shadowRadius, y: shadowRadius * 0.5)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.isPlaying ? 1 : 0.87)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: player.isPlaying)
    }

    private var trackMetaView: some View {
        VStack(spacing: 5) {
            HStack(spacing: 8) {
                MarqueeText(
                    text: player.currentTrack?.name ?? "",
                    fontSize: 21,
                    fontWeight: .bold,
                    tint: PlatformColor.white,
                    hugsText: true
                )
                .frame(height: 25)
                .layoutPriority(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
                // 切歌过渡：一个小胶囊说明「在换」，不再把整页拆掉重建。
                if player.isSwitchingTrack {
                    Text("加载中")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.white.opacity(0.12)))
                        .transition(.opacity)
                }
            }
            #if os(macOS)
            if let track = player.currentTrack {
                HStack {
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
                        .font(.caption)
                }
                    .menuIndicator(.hidden)
        .fixedSize()
                }
            }
            #endif
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: .system(size: 13.5),
                    color: .white.opacity(0.65),
                    scrolls: true,
                    centerWhenFitting: true,
                    platformFont: .systemFont(ofSize: 13.5),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .frame(maxWidth: 400)
    }

    private func leftColumn(artworkSize: CGFloat) -> some View {
        VStack(spacing: 26) {
            Spacer()

            if settings.nowPlayingMode == .vinyl {
                VinylTurntableView(
                    artworkImage: artworkImage,
                    isPlaying: player.isPlaying,
                    trackId: player.currentTrack?.id,
                    size: artworkSize,
                    onTap: {
                        player.togglePlayPause()
                    },
                    onNextTrack: {
                        player.next()
                    },
                    onPreviousTrack: {
                        player.previous()
                    }
                )
            } else {
                artworkView(size: artworkSize)
            }
            trackMetaView

            VStack(spacing: 14) {
                NowPlayingScrubber()
                    .frame(maxWidth: 380)
                controls(showsSoundEffects: true)
            }
            .swipeHideBottomBar(hidden: $bottomControlsSwipeHidden)

            Spacer()
        }
        .padding(.trailing, hasLyricsColumn ? 30 : 0)
    }

    private func controls(showsSoundEffects: Bool = false) -> some View {
        // Equal-width slots so the row always fits the screen: fixed-size
        // buttons in a plain HStack summed wider than a phone (≈430pt with the
        // like button), overflowing the layout and shoving the overlays and
        // metadata off the right edge. `maxWidth: .infinity` per control makes
        // the row scale to any width instead.
        HStack(spacing: 0) {
            // The like slot stays even when the track is briefly unavailable:
            // adding or removing it re-divides the equal-width row, which made
            // every other control jump sideways during a track change.
            Group {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track)
                    favoriteCircleButton(track: track, liked: liked, size: 15)
                    .accessibilityLabel(liked ? "取消喜欢" : "喜欢")
                } else {
                    Color.clear.frame(width: 40, height: 40)
                }
            }
            .frame(maxWidth: .infinity)

            #if os(iOS)
            let showFavoriteLeft = player.isFMMode || player.isStyleRadioMode
            #else
            let showFavoriteLeft = player.isFMMode
            #endif
            if showFavoriteLeft {
                Group {
                    if let track = player.currentTrack {
                        let liked = account.isLiked(track)
                        favoriteCircleButton(track: track, liked: liked, size: 14)
                            .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    } else {
                        Image(systemName: "heart")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.35))
                            .frame(width: 40, height: 40)
                            .background(.white.opacity(0.1), in: Circle())
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                // All three queue orders on the one button; the cycle skips
                // AutoMix wherever it could do nothing (AutoMix off, order
                // off), so this row keeps its present width and its two-state
                // behaviour there — as it does on iOS, which has no AutoMix at
                // all. Only the three values below differ per platform.
                circleButton(
                    icon: queueOrderIcon, size: 14,
                    tint: queueOrderIsActive ? Theme.accent : nil,
                    action: cycleQueueOrder
                )
                .accessibilityLabel("随机播放")
                .accessibilityAddTraits(player.shuffleEnabled ? .isSelected : [])
                .frame(maxWidth: .infinity)
                circleButton(icon: "backward.fill", size: 16) {
                    player.previous()
                }
                .accessibilityLabel("上一首")
                .frame(maxWidth: .infinity)
            }

            playPauseButton()
                .frame(maxWidth: .infinity)

            circleButton(icon: "forward.fill", size: 16) {
                player.next()
            }
            .accessibilityLabel("下一首")
            .frame(maxWidth: .infinity)

            RoutePickerButton(diameter: 40, glyphSize: 15)
                .frame(maxWidth: .infinity)

            #if os(iOS)
            if showsSoundEffects {
                SoundEffectsButton(
                    action: { showSoundEffects = true },
                    diameter: 40,
                    glyphSize: 15
                )
                .frame(maxWidth: .infinity)
            }
            #endif

            if player.isFMMode {
                Image(systemName: "wave.3.right.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 40, height: 40)
                    .frame(maxWidth: .infinity)
            } else {
                circleButton(
                    icon: player.repeatMode == .one ? "repeat.1" : "repeat",
                    size: 14,
                    tint: player.repeatMode != .off ? Theme.accent : nil
                ) {
                    player.cycleRepeatMode()
                }
                .accessibilityLabel("循环播放")
                .accessibilityValue(repeatModeAccessibilityValue)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityIdentifier("nowPlayingTransport")
    }

    private func playPauseButton(diameter: CGFloat = 58, glyphSize: CGFloat = 21) -> some View {
        Button {
            player.togglePlayPause()
        } label: {
            ZStack {
                Circle()
                    .fill(.white)
                    .frame(width: diameter, height: diameter)
                    .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: glyphSize, weight: .bold))
                    .foregroundStyle(.black.opacity(0.85))
                    .contentTransition(.opacity)
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
    }

    // MARK: - Queue-order control

    /// The queue-order button's three platform-dependent values. macOS cycles
    /// `listed → shuffled → autoMix`; iOS has no AutoMix and toggles shuffle.

    private var queueOrderIcon: String {
        "shuffle"
    }

    /// Spoken state of the repeat button, which cycles three modes.
    private var repeatModeAccessibilityValue: Text {
        switch player.repeatMode {
        case .off: return Text("不循环")
        case .all: return Text("列表循环")
        case .one: return Text("单曲循环")
        }
    }

    private var queueOrderIsActive: Bool {
        player.shuffleEnabled
    }

    private func cycleQueueOrder() {
        player.toggleShuffle()
    }

    private func circleButton(icon: String, size: CGFloat,
                              tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(tint ?? .white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
        }
        .buttonStyle(.pressable)
    }

    private func favoriteCircleButton(track: Track, liked: Bool, size: CGFloat) -> some View {
        FavoriteAccountButton(track: track) {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(liked ? Theme.heartColor : .white.opacity(0.8))
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.1), in: Circle())
                .contentShape(Circle())
        }
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private var lyricsColumn: some View {
        lyricsScroll(topInset: 200, bottomInset: 240, horizontalPadding: 24)
    }

    // MARK: - Regular right column

    /// The song's comments sit beside its lyrics, one switch away, so a song
    /// without lyrics still has a right column when it has comments.
    private var hasRegularRightColumn: Bool {
        hasLyricsColumn || commentsTrack != nil
    }

    private var commentsTrack: Track? {
        guard let track = player.currentTrack,
              SongCommentsMenuButton.isAvailable(for: track) else { return nil }
        return track
    }

    private var regularRightColumn: some View {
        ZStack(alignment: .top) {
            Group {
                if regularColumnPage == .comments, let track = commentsTrack {
                    RegularCommentsPanel(track: track)
                        .id(track.id)
                        .padding(.top, 52)
                        .transition(.opacity)
                } else if hasLyricsColumn {
                    lyricsColumn
                        .transition(.opacity)
                } else {
                    Text("暂无歌词")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if commentsTrack != nil {
                RegularColumnSwitch(selection: $regularColumnPage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: regularColumnPage)
    }

    /// The scrolling lyric list shared by the regular page and the
    /// landscape immersive page. Insets are the space parked above and below
    /// the lines so the active one can sit mid-viewport; the short landscape
    /// page needs them much smaller than a full-height window does.
    @ViewBuilder
    private func lyricsScroll(
        topInset: CGFloat,
        bottomInset: CGFloat,
        horizontalPadding: CGFloat
    ) -> some View {
        // 实现见 PlayerLyricsList：播放页与漫游横屏共用同一份歌词视图。
        PlayerLyricsList(
            topInset: topInset,
            bottomInset: bottomInset,
            horizontalPadding: horizontalPadding,
            isPlayerPage: true
        )
    }

}

/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
private struct LyricRowTopKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45
    var alignment: NSTextAlignment = .left
    var singleLine = false
    /// 擦亮（逐字跟随）那段文字的颜色；播放器白字，漫游浅底用黑字。
    var highlightColor: Color = .white
    /// 流光字体给这一行算出的色带片段；有值时压过单色歌词。
    var flow: LyricFlowSlice? = nil
    var followsLyricsScale = true
    var followsCustomColor = true

    var isPlayerPage = true
    @Environment(\.playerBackdropInk) private var backdropInk
    private var whiteInk: Bool { isPlayerPage && settings.usesWhitePlayerLyrics }
    private var solidPlayerInk: Color? {
        guard isPlayerPage, let backdropInk else { return nil }
        if !followsCustomColor { return backdropInk }
        guard !settings.playerFlowInk else { return nil }
        return whiteInk ? backdropInk : (settings.lyricInk ?? backdropInk)
    }
    private var flowColor: Color? { (!followsCustomColor || whiteInk) ? nil : flow?.head }

    @EnvironmentObject private var player: PlayerService
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared

    /// 「歌词显示」的字号倍率作用在排版尺寸上（不是 scaleEffect），行高和换行一起变化，
    /// 长句自然折行、不溢出屏幕。
    private var scaledSize: CGFloat { followsLyricsScale ? max(9, size * CGFloat(settings.lyricsScale)) : size }

    var body: some View {
        let _ = settings.lyricsFontName
        if verbatim, let words = line.words, !words.isEmpty {
            #if os(macOS)
            if isActive {
                KaraokeLyricLine(
                    line: line,
                    words: words,
                    size: scaledSize,
                    weight: weight,
                    color: flowColor ?? highlightColor,
                    alignment: alignment,
                    playing: player.isPlaying && windowVisibility.isVisible
                )
            } else {
                LyricText(
                    line: line, size: scaledSize, weight: weight,
                    color: solidPlayerInk?.opacity(0.28)
                        ?? (flowColor ?? highlightColor.opacity(inactiveOpacity)),
                    usesSettingsInk: followsCustomColor && solidPlayerInk == nil && !whiteInk && flowColor == nil, alignment: alignment
                )
            }
            #else
            TimelineView(.animation(
                minimumInterval: 1 / 30,
                paused: !isActive || !player.isPlaying || !windowVisibility.isVisible
            )) { _ in
                let alphas: [Double]? = isActive ? Self.alphas(for: line, words: words, at: player.livePlaybackTime) : nil
                if singleLine {
                    Text(Self.compactWipe(
                        line.text,
                        alphas: alphas ?? Array(repeating: isActive ? 1.0 : inactiveOpacity, count: line.text.count),
                        color: solidPlayerInk ?? (followsCustomColor ? (flowColor ?? settings.lyricInk ?? highlightColor) : highlightColor)
                    ))
                    .font(LyricFont.swiftUIFont(size: scaledSize, weight: weight, rounded: false))
                    .lineLimit(1)
                    .multilineTextAlignment(.center)
                } else {
                    LyricText(
                        line: line, size: scaledSize, weight: weight,
                        color: solidPlayerInk?.opacity(isActive ? 1 : 0.28)
                            ?? (flowColor ?? highlightColor.opacity(isActive ? 1 : inactiveOpacity)),
                        usesSettingsInk: followsCustomColor && solidPlayerInk == nil && !whiteInk && flowColor == nil, alignment: alignment, alphas: alphas
                    )
                }
            }
            #endif
        } else {
            LyricText(
                line: line, size: scaledSize, weight: weight,
                color: solidPlayerInk?.opacity(isActive ? 1 : 0.28)
                    ?? (flowColor ?? highlightColor.opacity(isActive ? 1 : inactiveOpacity)),
                usesSettingsInk: followsCustomColor && solidPlayerInk == nil && !whiteInk && flowColor == nil, alignment: alignment
            )
        }
    }

    #if os(iOS)
    // Text keeps the preview's one-line ellipsis even when the full lyric wraps.
    private static func compactWipe(
        _ text: String, alphas: [Double], color: Color = .white
    ) -> AttributedString {
        var result = AttributedString()
        for (index, character) in text.enumerated() {
            var fragment = AttributedString(String(character))
            fragment.foregroundColor = color.opacity(index < alphas.count ? alphas[index] : 1)
            result.append(fragment)
        }
        return result
    }
    #endif

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim. A word's time is shared by
    /// its letters; punctuation and spaces take none and light up with the
    /// character before them (or the first one, when they open the line).
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let unsung = 0.28
        var out: [Double] = []
        for word in words {
            let chars = Array(word.text)
            guard !chars.isEmpty else { continue }
            let letters = chars.indices.filter { chars[$0].isLetter || chars[$0].isNumber }
            let slots = letters.isEmpty ? Array(chars.indices) : letters
            // A token the service timed at nothing still ramps, over 50 ms.
            let per = max(word.duration, 0.05) / Double(slots.count)
            var lit: [Int: Double] = [:]
            for (slot, index) in slots.enumerated() {
                let frac = min(max((time - (word.start + per * Double(slot))) / per, 0), 1)
                lit[index] = unsung + (1 - unsung) * frac
            }
            let opening = lit[slots[0]] ?? unsung
            for index in chars.indices {
                out.append(lit[index] ?? out.last ?? opening)
            }
        }
        // The words' text joined is the line's text; should they ever differ,
        // keep one opacity per character of the line.
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return out }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(out.dropFirst(leading).prefix(line.text.count))
    }
}

#if os(iOS)
private struct IOSImmersiveLyricsColumn: View {
    @Environment(\.playerBackdropInk) private var backdropInk
    @Environment(\.isLyricsTapSuppressed) private var isLyricsTapSuppressed
    private var annotationInk: Color {
        #if os(iOS)
        if let backdropInk, !settings.playerFlowInk {
            return settings.usesWhitePlayerLyrics ? backdropInk : (settings.lyricInk ?? backdropInk)
        }
        #endif
        return .white
    }
    var isVisible = true

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager

    @State private var activeIndex: Int?
    @State private var isUserScrolling = false
    /// 可视区高度变化后的归中任务，连续变化时只保留最后一次。
    @State private var recenterTask: Task<Void, Never>?
    /// 流光字体要用：每一行在屏幕上的位置 + 歌词可视区的高度。
    @State private var rowTops: [Int: CGFloat] = [:]
    @State private var viewportTop: CGFloat = 0
    @State private var viewportHeight: CGFloat = 1

    var body: some View {
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                ScrollViewReader { proxy in
                    GeometryReader { viewport in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            Color.clear.frame(height: 72)
                            ForEach(lyrics.lines) { line in
                                lyricLine(
                                    line,
                                    isActive: line.id == activeIndex,
                                    flow: settings.playerFlowInk ? flowSlice(for: line.id) : nil
                                )
                                .id(line.id)
                                .background(GeometryReader { geo in
                                    Color.clear.preference(key: LyricRowTopKey.self,
                                                           value: [line.id: geo.frame(in: .global).minY])
                                })
                            }
                            Color.clear.frame(height: 96)
                        }
                        .padding(.horizontal, 4)
                    }
                    .onPreferenceChange(LyricRowTopKey.self) { tops in rowTops = tops }
                    .onAppear {
                        viewportTop = viewport.frame(in: .global).minY
                        viewportHeight = max(1, viewport.size.height)
                    }
                    .onChange(of: viewport.size.height) { height in
                        viewportTop = viewport.frame(in: .global).minY
                        viewportHeight = max(1, height)
                        // 操控区收起/展开会让可视区变高变矮，当前行跟着偏出中心；
                        // 等高度动画走完再按同一条曲线归中一次，中间不逐帧追。
                        recenterTask?.cancel()
                        recenterTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(360))
                            guard !Task.isCancelled, !isUserScrolling, let activeIndex else { return }
                            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38)) {
                                proxy.scrollTo(activeIndex, anchor: .center)
                            }
                        }
                    }
                    .mask(edgeMask)
                    .accessibilityIdentifier("syncedLyricsScroll")
                    .onChange(of: lyricsCursor.activeIndex) { index in
                        guard index != activeIndex else { return }
                        activeIndex = index
                        guard !isUserScrolling, let index else { return }
                        withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38)) {
                            proxy.scrollTo(index, anchor: .center)
                        }
                    }
                    .onAppear {
                        adoptCursor(proxy: proxy)
                    }
                    .onChange(of: player.currentTrack?.id) { _ in
                        activeIndex = nil
                    }
                    .lyricsScrollTracking(isUserScrolling: $isUserScrolling) {
                        guard let activeIndex else { return }
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                            proxy.scrollTo(activeIndex, anchor: .center)
                        }
                    }
                    }
                    
                }
            } else if player.lyrics?.isInstrumental == true {
                VStack(spacing: 10) {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.4))
                    Text("纯音乐，请欣赏")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.isLoadingLyrics {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("暂无歌词")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.dynamicTypeSize, .large)
    }


    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) {
                proxy.scrollTo(index, anchor: .center)
            }
        }
    }

    private var edgeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 只按「此刻看得见的那几句」铺色：第一句取起始色、最后一句取末尾色。
    /// 整屏线性铺开时色差被拉平，这里改成按可见行的序号走，中段才真正融到一起。
    private func flowSlice(for id: Int) -> LyricFlowSlice {
        let visible = rowTops
            .filter { $0.value >= viewportTop - 8 && $0.value <= viewportTop + viewportHeight }
            .keys.sorted()
        guard visible.count > 1, let index = visible.firstIndex(of: id) else {
            return settings.flowRamp.slice(at: visible.isEmpty || id == visible.first ? 0 : 1)
        }
        return settings.flowRamp.slice(at: Double(index) / Double(visible.count - 1))
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool, flow: LyricFlowSlice? = nil) -> some View {
        Button {
            guard !isLyricsTapSuppressed() else { return }
            AppTouchFeedback.perform()
            player.seek(to: line.time)
        } label: {
            VStack(alignment: settings.lyricsAlignment.frameAlignment.horizontal, spacing: 5) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: isActive ? 15 : 13, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.75 : 0.4))
                }

                LyricMainText(
                    line: line,
                    isActive: isActive,
                    // 以高亮时的实际宽度换行，非当前行只缩小，避免长句放大后超出边界。
                    size: 22 * 1.12,
                    weight: isActive ? .bold : .semibold,
                    verbatim: isVisible && settings.verbatimLyrics,
                    alignment: settings.lyricsAlignment.nsTextAlignment,
                    flow: flow
                )
                .background { if isActive { ActiveLyricPosition(lineID: line.id) } }

                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: isActive ? 16 : 14, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.75 : 0.4))
                }
            }
            .multilineTextAlignment(settings.lyricsAlignment.textAlignment)
            .frame(maxWidth: .infinity, alignment: settings.lyricsAlignment.frameAlignment)
            .contentShape(Rectangle())
            .opacity(settings.playerFlowInk && !isActive && !isUserScrolling ? 0.78 : 1)
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(isActive ? 1.0 : 1.0 / 1.12, anchor: settings.lyricsAlignment.scaleAnchor)
        }
        .buttonStyle(.plain)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.36), value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }
}

// MARK: - Compact now-playing sections

private enum ImmersiveArtworkTransition {
    /// A time-based ease-out curve stays fluid at the display's native refresh rate.
    static let animation = Animation.timingCurve(
        0.16,
        1,
        0.3,
        1,
        duration: 0.42
    )
    static let compactArtworkDimension: CGFloat = 62
    static let compactHeaderSpacing: CGFloat = 13
    static let expandedMetadataOffset = -(
        compactArtworkDimension + compactHeaderSpacing
    )
}

private enum ImmersiveArtworkFrame: Hashable {
    case compact
    case expanded
}

private struct ImmersiveArtworkFramePreferenceKey: PreferenceKey {
    static var defaultValue: [ImmersiveArtworkFrame: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [ImmersiveArtworkFrame: Anchor<CGRect>],
        nextValue: () -> [ImmersiveArtworkFrame: Anchor<CGRect>]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct CompactTrackHeader: View {
    @AppStorage("player.artworkFlow") private var artworkFlow = true
    #if os(iOS)
    @AppStorage("customGlass") private var customGlass = false
    @Environment(\.editRepeatCount) private var editRepeatCount
    @Environment(\.openLogin) private var openLogin
    #endif
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?
    @State private var showLyricSize = false
    @State private var showBottomActionsSettings = false

    let showsExpandedArtwork: Bool
    let onOpenDestination: (Destination) -> Void
    /// Tap handler for the compact cover (used to collapse lyrics back to
    /// artwork). The real image floats above this placeholder with hit-testing
    /// disabled, so taps land here.
    var onTapArtwork: (() -> Void)? = nil
    /// 音效与音量的入口从底部按钮搬到了右上角菜单，由页面注入。
    var onOpenSoundEffects: (() -> Void)? = nil
    var onToggleVolume: (() -> Void)? = nil
    var hidesArtworkSlot: Bool = false
    var landscape = false

    private var currentPlayModeTitle: String {
        if player.repeatMode == .one { return "单曲循环" }
        return player.shuffleEnabled ? "随机播放" : "列表循环"
    }

    private var currentPlayModeIcon: String {
        if player.repeatMode == .one { return "repeat.1" }
        return player.shuffleEnabled ? "shuffle" : "repeat"
    }

    var body: some View {
        HStack(spacing: hidesArtworkSlot ? 0 : ImmersiveArtworkTransition.compactHeaderSpacing) {
            if !hidesArtworkSlot {
                Color.clear
                    .frame(
                        width: ImmersiveArtworkTransition.compactArtworkDimension,
                        height: ImmersiveArtworkTransition.compactArtworkDimension
                    )
                    .anchorPreference(
                        key: ImmersiveArtworkFramePreferenceKey.self,
                        value: .bounds
                    ) { [.compact: $0] }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard let onTapArtwork else { return }
                        AppTouchFeedback.perform()
                        onTapArtwork()
                    }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(player.currentTrack?.name ?? "")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if player.currentTrack?.fee == 1 {
                        VIPBadge()
                    }
                }
                if let track = player.currentTrack {
                    NowPlayingTrackDestinationLinks(
                        track: track,
                        font: .subheadline,
                        color: .white.opacity(0.62),
                        showsAlbum: true, scrolls: landscape,
                        platformFont: .preferredFont(forTextStyle: .subheadline),
                        onOpenDestination: onOpenDestination
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .offset(
                x: showsExpandedArtwork && !hidesArtworkSlot
                    ? ImmersiveArtworkTransition.expandedMetadataOffset
                    : 0
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("immersiveTrackMetadata")

            if let track = player.currentTrack {
                let liked = account.isLiked(track)
                HStack(spacing: 0) {
                    FavoriteAccountButton(track: track) {
                        Image(systemName: landscape ? (liked ? "star.fill" : "star") : (liked ? "heart.fill" : "heart"))
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(landscape ? Color.white : (liked ? Theme.heartColor : .white.opacity(0.88)))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(liked ? "取消收藏" : "收藏")
                    .accessibilityIdentifier("immersiveFavoriteButton")

                    #if os(iOS)
                    if #unavailable(iOS 26.0), !customGlass {
                        IOSLegacyPlayerMoreMenuButton(config: .init(
                            track: track,
                            player: player,
                            account: account,
                            settings: settings,
                            artworkFlow: $artworkFlow,
                            showsBottomActions: true,
                            showsAirPlay: false,
                            showsPlaybackMode: true,
                            onComments: { commentsTrack = track },
                            onLyricSize: { showLyricSize = true },
                            onBottomActions: { showBottomActionsSettings = true },
                            onAddToPlaylist: { showAddToPlaylist = true },
                            onSoundEffects: onOpenSoundEffects,
                            onAirPlay: nil,
                            onEditRepeatCount: editRepeatCount,
                            onOpenLogin: openLogin,
                            symbolSize: 21,
                            symbolWeight: .medium,
                            tintColor: UIColor.white.withAlphaComponent(0.88)
                        ))
                        .frame(width: 44, height: 44)
                    } else {
                        compactSwiftUIMoreMenu(for: track)
                    }
                    #else
                    compactSwiftUIMoreMenu(for: track)
                    #endif
                }
            }
        }
        .accessibilityElement(children: .contain)
        .addToPlaylistPicker(isPresented: $showAddToPlaylist) {
            player.currentTrack.map { AddToPlaylistSheet(track: $0) }
        }
        .sheet(isPresented: $showLyricSize) {
            LyricSizeSheet()
        }
        .sheet(isPresented: $showBottomActionsSettings) {
            NavigationStack {
                PlayerBottomActionsSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showBottomActionsSettings = false }
                        }
                    }
            }
            .environmentObject(settings)
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }

    @ViewBuilder
    private func compactSwiftUIMoreMenu(for track: Track) -> some View {
                    PlayerMoreMenu(title: track.name) {
                        SongCommentsMenuButton(track: track, showsIcons: true) {
                            commentsTrack = track
                        }
                        #if os(iOS)
                        PlaybackSourceMenu()
                        #endif
                        PlayerSubmenu {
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
                        PlayerSubmenu {
                            Button {
                                showLyricSize = true
                            } label: {
                                Label("歌词显示", systemImage: "textformat.size")
                            }
                            Button {
                                showBottomActionsSettings = true
                            } label: {
                                Label("底部常用功能", systemImage: "slider.horizontal.3")
                            }
                            Toggle(isOn: $settings.appleMusicPlayerEnabled) {
                                Label("Apple Music 播放器", systemImage: "music.note")
                            }
                            Toggle(isOn: $artworkFlow) {
                                Label("背景流光", systemImage: "sparkles")
                            }
                            Toggle(isOn: $settings.hideTransportWhilePlaying) {
                                Label("播放时收起操控栏", systemImage: "rectangle.compress.vertical")
                            }
                        } label: {
                            Label("美化", systemImage: "sparkles")
                        }
                        TrackDownloadActions(track: track, showsIcons: true)
                        Divider()

                        Button {
                            showAddToPlaylist = true
                        } label: {
                            Label("加入歌单…", systemImage: "music.note.list")
                        }

                        Divider()

                        #if os(iOS)
                        if let onOpenSoundEffects {
                            Button {
                                onOpenSoundEffects()
                            } label: {
                                Label("音效", systemImage: "waveform")
                            }
                        }

                        PlayerSubmenu {
                            Button {
                                player.applyPlaybackMode(.shuffle)
                            } label: {
                                if player.repeatMode != .one && player.shuffleEnabled {
                                    Label("随机播放", systemImage: "checkmark")
                                } else {
                                    Label("随机播放", systemImage: "shuffle")
                                }
                            }

                            Button {
                                player.applyPlaybackMode(.loopAll)
                            } label: {
                                if player.repeatMode != .one && !player.shuffleEnabled {
                                    Label("列表循环", systemImage: "checkmark")
                                } else {
                                    Label("列表循环", systemImage: "repeat")
                                }
                            }

                            Button {
                                player.applyPlaybackMode(.loopOne)
                            } label: {
                                if player.repeatMode == .one {
                                    Label("单曲循环", systemImage: "checkmark")
                                } else {
                                    Label("单曲循环", systemImage: "repeat.1")
                                }
                            }
                            RepeatCountButton()
                        } label: {
                            Label(currentPlayModeTitle, systemImage: currentPlayModeIcon)
                        }

                        SleepTimerMenu(player: player)
                        #endif

                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    #if os(iOS)
                    // Let the native menu animate from a stable source frame.
                    .buttonStyle(.plain)
                    #else
                    .buttonStyle(.pressable)
                    #endif
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("immersiveMoreMenu")
    }
}

#if os(iOS)
enum LandscapePanel {
    case lyrics, comments, queue
}

/// The panel belongs to this layout so rotation never writes portrait preferences.
struct LandscapePlayerColumns<Metadata: View, Actions: View, Lyrics: View>: View {
    let size: CGSize
    let image: PlatformImage?
    let openAlbum: (() -> Void)?
    let actionCount: Int
    var controlsOnLeading = false
    @ViewBuilder let metadata: (CGFloat) -> Metadata
    @ViewBuilder let actions: (Binding<LandscapePanel>, CGFloat) -> Actions
    @ViewBuilder let lyrics: (CGFloat) -> Lyrics

    @EnvironmentObject private var player: PlayerService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismissNowPlayingDragAction) private var dismissDrag
    @Environment(\.nowPlayingUsesCustomDismissDrag) private var usesCustomDismissDrag
    @State private var panel = LandscapePanel.lyrics
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @GestureState private var dismissTouchActive = false
    @State private var ownsDismissDrag = false
    @GestureState private var draggingLyrics = false
    @State private var controlsHidden = false
    @State private var activity = 0
    /// 横屏底部播放胶囊上滑隐藏（下滑/点底部把手恢复）。
    @State private var bottomBarSwipeHidden = false

    private var canHide: Bool {
        settings.hideTransportWhilePlaying && player.isPlaying && player.showNowPlaying
            && panel == .lyrics && !voiceOver && !draggingLyrics
    }

    private func revealControls() {
        controlsHidden = false
        activity &+= 1
    }

    private func landscapeButtons<Buttons: View>(_ buttons: Buttons) -> some View {
        let hidden = canHide && controlsHidden
        return buttons
            .simultaneousGesture(TapGesture().onEnded { revealControls() })
            .opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: hidden)
    }

    var body: some View {
        let margin = min(24, size.width * 0.03)
        let gap = min(44, max(16, size.width * 0.04))
        let width = max(0, size.width - margin * 2 - gap)
        let left = width * 0.46
        let right = width - left
        let height = max(0, size.height - 32)
        let side = max(1, min(480, left - 12, height - 74))
        let count = CGFloat(max(1, actionCount))
        let spacing = min(8, max(0, (right - 44 * count) / max(1, count - 1)))
        let toolsWidth = 44 * count + spacing * (count - 1)
        HStack(spacing: gap) {
            VStack(spacing: 14) {
                cover(side: side)
                    .frame(maxHeight: .infinity)
                metadata(min(left, max(260, side)))
                    .frame(height: 54)
            }
            .frame(width: left, height: height)

            Group {
                if panel == .queue {
                    AppleMusicInlineQueueView()
                        .modifier(ReadableGlassPanel())
                        .padding(.vertical, 70)
                } else if panel == .comments, let track = player.currentTrack {
                    RegularCommentsPanel(track: track)
                        .id(track.id)
                        .environment(\.colorScheme, .dark)
                        .padding(.vertical, 70)
                } else {
                    GeometryReader { viewport in
                        lyrics(viewport.size.height)
                            .frame(width: viewport.size.width, height: viewport.size.height)
                            .clipped()
                            .contentShape(Rectangle())
                            .simultaneousGesture(DragGesture(minimumDistance: 6)
                                .updating($draggingLyrics) { drag, active, _ in
                                    if abs(drag.translation.height) > abs(drag.translation.width) {
                                        active = true
                                    }
                                })
                    }
                    .ignoresSafeArea(.container, edges: .vertical)
                }
            }
            .frame(width: right, height: size.height)
            // 位于歌词和按钮之间。全局坐标不会随播放器偏移，左栏进度环不参与。
            .overlay(alignment: .topTrailing) {
                if usesCustomDismissDrag, let dismissDrag {
                    Color.clear
                        .frame(width: min(right, max(0, size.width / 2 - margin)),
                               height: NowPlayingPresentationMetrics.landscapeIndicatorHitHeight)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                            .updating($dismissTouchActive) { _, active, _ in active = true }
                            .onChanged { value in
                                let delta = value.translation
                                // 只在接管前判断方向。折返时横向偏移可能超过剩余下拉距离。
                                if !ownsDismissDrag {
                                    guard delta.height > abs(delta.width) else { return }
                                    ownsDismissDrag = true
                                }
                                dismissDrag.onChanged(max(0, delta.height))
                            }
                            .onEnded { value in
                                guard ownsDismissDrag else { return }
                                ownsDismissDrag = false
                                dismissDrag.onEnded(max(0, value.translation.height), value.predictedEndTranslation.height)
                            })
                        .onChange(of: dismissTouchActive) { active in
                            // 系统取消时 DragGesture 不会调用 onEnded。
                            guard !active, ownsDismissDrag else { return }
                            ownsDismissDrag = false
                            dismissDrag.onEnded(0, 0)
                        }
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: controlsOnLeading ? .topLeading : .topTrailing) {
                landscapeButtons(
                    actions($panel, spacing)
                        .frame(width: toolsWidth, height: 44)
                        .compatGlass(interactive: true, in: Capsule())
                )
                    .scaleEffect(min(1, right / toolsWidth), anchor: controlsOnLeading ? .leading : .trailing)
                    .padding(.top, 16)
            }
            .overlay(alignment: controlsOnLeading ? .bottomLeading : .bottomTrailing) {
                landscapeButtons(
                    CompactTransportControls(landscape: true)
                        .frame(width: min(right, 148), height: 44)
                        .compatGlass(interactive: true, in: Capsule())
                )
                    .swipeHideBottomBar(hidden: $bottomBarSwipeHidden)
                    .accessibilityIdentifier("landscapeTransportRow")
                    .padding(.bottom, 21)
            }
        }
        .frame(width: size.width, height: size.height)
        .onChange(of: player.showNowPlaying) { visible in
            if visible { panel = .lyrics }
        }
        .onChange(of: canHide) { _ in revealControls() }
        .onChange(of: player.currentTrack?.id) { _ in activity &+= 1 }
        .task(id: canHide ? activity : nil) {
            guard canHide, !controlsHidden else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, canHide else { return }
            controlsHidden = true
        }
    }

    private func cover(side: CGFloat) -> some View {
        let art = AppleMusicPortraitArtwork(image: image, isArtworkPage: false, isPlaying: player.isPlaying)
            .frame(width: side, height: side)
            .shadow(color: .black.opacity(0.28), radius: 20, y: 10)
        return Group {
            if let openAlbum {
                Button(action: openAlbum) { art }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑")
            } else if panel != .lyrics {
                Button { panel = .lyrics } label: { art }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回歌词")
            } else {
                art
            }
        }
        .overlay {
            LandscapeCoverProgress(side: side)
                .id(player.currentTrack?.id)
        }
        .scaleEffect(player.isPlaying ? 1 : 0.84)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86), value: player.isPlaying)
    }
}
#endif

private struct CompactTransportControls: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore

    var landscape = false

    var body: some View {
        HStack(spacing: 0) {
            if player.isFMMode || player.isStyleRadioMode {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track)
                    FavoriteAccountButton(track: track) {
                        Image(systemName: liked ? "heart.fill" : "heart")
                            .font(.system(size: landscape ? 21 : 25, weight: .semibold))
                            .foregroundStyle(liked ? Theme.heartColor : .white)
                            .frame(maxWidth: .infinity, minHeight: landscape ? 44 : 58)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(liked ? "取消收藏" : "收藏")
                } else {
                    Image(systemName: "heart")
                        .font(.system(size: landscape ? 21 : 25, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                        .frame(maxWidth: .infinity, minHeight: landscape ? 44 : 58)
                }
            } else {
                Button(action: player.previous) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: landscape ? 21 : 25, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: landscape ? 44 : 58)
                }
                .accessibilityLabel("上一首")
            }

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: landscape ? 26 : 36, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(maxWidth: .infinity, minHeight: landscape ? 44 : 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: landscape ? 21 : 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: landscape ? 44 : 58)
            }
            .accessibilityLabel("下一首")
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }
}

#if os(iOS)
/// 歌词页右下角的快捷翻译 / 发音开关：按当前歌词内容自动识别显示，无翻译/发音时不占位。
private struct LyricsQuickDisplayToggles: View {
    @Environment(\.playerBackdropInk) private var backdropInk
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager

    private var hasTranslation: Bool {
        player.lyrics?.lines.contains {
            guard let t = $0.translation else { return false }
            return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private var hasRomaji: Bool {
        player.lyrics?.lines.contains {
            guard let r = $0.romaji else { return false }
            return !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private var hasFurigana: Bool {
        player.lyrics?.lines.contains { $0.furigana != nil } == true
    }

    private var offerJyutping: Bool { player.lyrics?.canRequestJyutping == true }
    private var hasPronunciation: Bool { hasRomaji || hasFurigana || offerJyutping }

    private var pronunciationEnabled: Bool {
        switch settings.lyricsAnnotation {
        case .off: return false
        case .romaji: return hasRomaji
        case .furigana: return hasFurigana
        }
    }

    var body: some View {
        if hasPronunciation || hasTranslation {
            let ink = backdropInk ?? .white
            let align = settings.lyricsAlignment
            HStack(spacing: 8) {
                switch align {
                case .left:
                    Spacer(minLength: 0)
                    if hasPronunciation { pronunciationButton(ink: ink) }
                    if hasTranslation { translationButton(ink: ink) }
                case .center:
                    if hasPronunciation { pronunciationButton(ink: ink) }
                    Spacer(minLength: 0)
                    if hasTranslation { translationButton(ink: ink) }
                case .right:
                    if hasTranslation { translationButton(ink: ink) }
                    if hasPronunciation { pronunciationButton(ink: ink) }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.easeInOut(duration: 0.18), value: pronunciationEnabled)
            .animation(.easeInOut(duration: 0.18), value: settings.showLyricsTranslation)
            .animation(.easeInOut(duration: 0.2), value: align)
        }
    }

    private func pronunciationButton(ink: Color) -> some View {
        quickButton(title: "音", isOn: pronunciationEnabled, ink: ink,
                    label: pronunciationEnabled ? "隐藏发音" : (offerJyutping ? "显示粤拼" : "显示发音")) {
            AppTouchFeedback.perform()
            if pronunciationEnabled {
                settings.lyricsAnnotation = .off
            } else {
                if offerJyutping { player.requestJyutping() }
                settings.lyricsAnnotation = (hasRomaji || offerJyutping) ? .romaji : .furigana
            }
        }
    }

    private func translationButton(ink: Color) -> some View {
        quickButton(title: "译", isOn: settings.showLyricsTranslation, ink: ink,
                    label: settings.showLyricsTranslation ? "隐藏翻译" : "显示翻译") {
            AppTouchFeedback.perform()
            settings.showLyricsTranslation.toggle()
        }
    }

    private func quickButton(title: String, isOn: Bool, ink: Color, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ink.opacity(isOn ? 1.0 : 0.46))
                .frame(width: 30, height: 30)
                .background(ink.opacity(isOn ? 0.22 : 0.10), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct CompactVolumePopover: View {
    @EnvironmentObject private var player: PlayerService
    @State private var isDragging = false

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 16, weight: .medium))

            GeometryReader { geo in
                let height = geo.size.height
                let fraction = min(max(CGFloat(player.volume), 0), 1)
                ZStack(alignment: .bottom) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white.opacity(0.82))
                        .frame(height: height * fraction)
                }
                .frame(width: isDragging ? 12 : 8)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            isDragging = true
                            updateVolume(at: value.location.y, height: height)
                        }
                        .onEnded { value in
                            updateVolume(at: value.location.y, height: height)
                            isDragging = false
                        }
                )
                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isDragging)
            }
            .frame(width: 32, height: 132)
            .accessibilityElement()
            .accessibilityLabel("音量")
            .accessibilityValue("\(Int((player.volume * 100).rounded()))%")
            .accessibilityAdjustableAction(adjustVolume)

            Image(systemName: player.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                .font(.system(size: 14, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .appMaterial(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(alignment: .bottom) {
            Triangle()
                .fill(.white.opacity(0.18))
                .frame(width: 16, height: 8)
                .offset(y: 8)
        }
    }

    private func updateVolume(at location: CGFloat, height: CGFloat) {
        guard height > 0 else { return }
        player.volume = Float(min(max(1 - location / height, 0), 1))
    }

    private func adjustVolume(_ direction: AccessibilityAdjustmentDirection) {
        let step: Float = 0.05
        switch direction {
        case .increment:
            player.volume = min(player.volume + step, 1)
        case .decrement:
            player.volume = max(player.volume - step, 0)
        @unknown default:
            break
        }
    }
}

private struct CompactVolumeButtonAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private struct CompactSecondaryControls: View {
    @Environment(\.playerBackdropInk) private var backdropInk
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager

    // 自建玻璃固定使用白色图标和深色材质，选中时保留平台强调色。
    @AppStorage("customGlass") private var customGlass = false
    private var lightBackdrop: Bool { !customGlass && backdropInk == Color.black }
    private var buttonInk: Color { customGlass ? .white : (backdropInk ?? .white).opacity(0.72) }
    private var selectedInk: Color { lightBackdrop ? Theme.accentDeep : Theme.accent }
    @Binding var showsVolumeControl: Bool
    let showsLyrics: Bool
    let showsQueue: Bool
    let onToggleLyrics: () -> Void
    let onToggleQueue: () -> Void
    let onOpenComments: () -> Void
    let onOpenSoundEffects: () -> Void
    @State private var showAddToPlaylist = false

    var landscapeSpacing: CGFloat? = nil
    var showsComments = false

    private var actions: [PlayerBottomAction] {
        settings.playerBottomActions.filter { landscapeSpacing == nil || $0 != .lyrics }
    }

    @ViewBuilder
    private func styledIcon<Icon: View>(selected: Bool = false, @ViewBuilder icon: () -> Icon) -> some View {
        if landscapeSpacing != nil {
            icon()
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle((backdropInk ?? .white).opacity(selected ? 1 : 0.72))
                .frame(width: 44, height: 44)
                .background {
                    Circle()
                        .fill((backdropInk ?? .white).opacity(selected ? 0.18 : 0))
                        .padding(3)
                }
                .contentShape(Circle())
        } else if settings.playerBottomLiquidButtons {
            icon()
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(selected ? selectedInk : buttonInk)
                .frame(width: 50, height: 50)
                .compatGlass(interactive: true, in: Circle())
                .environment(\.colorScheme, lightBackdrop ? .light : .dark)
                .frame(maxWidth: .infinity)
        } else {
            let flatLightBackdrop = backdropInk == Color.black
            let flatInk = (backdropInk ?? .white).opacity(0.72)
            let flatSelectedInk = flatLightBackdrop ? Theme.accentDeep : Theme.accent
            icon()
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(selected ? flatSelectedInk : flatInk)
                .frame(width: 50, height: 50)
                .background((backdropInk ?? .white).opacity(0.08), in: Circle())
                .contentShape(Circle())
                .frame(maxWidth: .infinity)
        }
    }

    var body: some View {
        // 底部常用按钮由“设置 → 播放器 → 底部常用功能管理”定制，2...5 个。
        HStack(spacing: landscapeSpacing ?? 0) {
            ForEach(actions) { action in
                control(for: action)
            }
        }
        .addToPlaylistPicker(isPresented: $showAddToPlaylist) {
            player.currentTrack.map { AddToPlaylistSheet(track: $0) }
        }
    }

    @ViewBuilder
    private func control(for action: PlayerBottomAction) -> some View {
        switch action {
        case .lyrics:
            secondaryButton(
                icon: showsLyrics && !showsQueue ? "quote.bubble.fill" : "quote.bubble",
                label: showsLyrics ? "显示封面" : "显示歌词",
                isActive: showsLyrics && !showsQueue,
                identifier: "lyrics"
            ) { onToggleLyrics() }

        case .comments:
            secondaryButton(icon: "text.bubble", label: showsComments ? "返回歌词" : "查看评论", isActive: showsComments, identifier: "comments") {
                onOpenComments()
            }

        case .queue:
            secondaryButton(
                icon: "list.bullet",
                label: showsQueue ? "关闭播放列表" : "播放列表",
                isActive: showsQueue,
                identifier: "queue"
            ) { onToggleQueue() }

        case .source:
            glassMenuLabel {
                PlaybackSourceMenu()
            }
            .accessibilityIdentifier("nowPlayingBottom-source")

        case .playNext:
            secondaryButton(
                icon: "text.line.first.and.arrowtriangle.forward",
                label: "下一首播放",
                identifier: "playNext"
            ) {
                guard let track = player.currentTrack else { return }
                player.addToPlayNext(track)
            }
            .disabled(player.currentTrack == nil)

        case .addToPlaylist:
            secondaryButton(icon: "music.note.list", label: "加入歌单", identifier: "addToPlaylist") {
                guard player.currentTrack != nil else { return }
                showAddToPlaylist = true
            }
            .disabled(player.currentTrack == nil)

        case .soundEffects:
            secondaryButton(icon: "waveform", label: "音效", identifier: "soundEffects") {
                onOpenSoundEffects()
            }

        case .playMode:
            secondaryMenu(
                icon: currentPlayModeIcon,
                label: "播放方式",
                identifier: "playMode"
            ) {
                Button {
                    player.applyPlaybackMode(.shuffle)
                } label: {
                    if player.repeatMode != .one && player.shuffleEnabled {
                        Label("随机播放", systemImage: "checkmark")
                    } else {
                        Label("随机播放", systemImage: "shuffle")
                    }
                }
                Button {
                    player.applyPlaybackMode(.loopAll)
                } label: {
                    if player.repeatMode != .one && !player.shuffleEnabled {
                        Label("列表循环", systemImage: "checkmark")
                    } else {
                        Label("列表循环", systemImage: "repeat")
                    }
                }
                Button {
                    player.applyPlaybackMode(.loopOne)
                } label: {
                    if player.repeatMode == .one {
                        Label("单曲循环", systemImage: "checkmark")
                    } else {
                        Label("单曲循环", systemImage: "repeat.1")
                    }
                }
                RepeatCountButton()
            }

        case .sleep:
            glassMenuLabel {
                SleepTimerMenu(player: player)
            }
            .accessibilityIdentifier("nowPlayingBottom-sleep")

        case .download:
            if let track = player.currentTrack {
                secondaryMenu(
                    icon: "arrow.down.circle",
                    label: "下载",
                    identifier: "download"
                ) {
                    TrackDownloadActions(track: track, showsIcons: true)
                }
            } else {
                secondaryButton(icon: "arrow.down.circle", label: "下载", identifier: "download") {}
                    .disabled(true)
            }
        }
    }

    private var currentPlayModeIcon: String {
        if player.repeatMode == .one { return "repeat.1" }
        return player.shuffleEnabled ? "shuffle" : "repeat"
    }

    private var volumeIcon: String {
        let volume = player.volume
        if volume == 0 { return "speaker.slash" }
        if volume < 0.5 { return "speaker.wave.1" }
        return "speaker.wave.2"
    }

    private func secondaryButton(
        icon: String,
        label: String,
        isActive: Bool = false,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            styledIcon(selected: isActive) { Image(systemName: icon) }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("nowPlayingBottom-\(identifier)")
    }

    private func secondaryMenu<Content: View>(
        icon: String,
        label: String,
        identifier: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Menu {
            content()
        } label: {
            styledIcon { Image(systemName: icon) }
        }
        // 不设 buttonStyle 时 iOS 26 给 Menu 默认玻璃胶囊背景并撑满
        // styledIcon 的 maxWidth，播放方式按钮就成了宽胶囊、和同排圆钮不一致；
        // Apple Music 模式的同款 Menu 一直带 .pressable，所以那边正常。
        .buttonStyle(.pressable)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("nowPlayingBottom-\(identifier)")
    }

    private func glassMenuLabel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        // 同 secondaryMenu：里面的 Menu 不能吃系统默认玻璃胶囊背景。
        styledIcon { content().labelStyle(.iconOnly) }
            .buttonStyle(.pressable)
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
        }
    }
}
#endif

private struct IOSMinimalLyricsColumn: View {
    @Environment(\.playerBackdropInk) private var backdropInk
    @Environment(\.isLyricsTapSuppressed) private var isLyricsTapSuppressed
    private var annotationInk: Color {
        #if os(iOS)
        if let backdropInk, !settings.playerFlowInk {
            return settings.usesWhitePlayerLyrics ? backdropInk : (settings.lyricInk ?? backdropInk)
        }
        #endif
        return .white
    }
    @EnvironmentObject private var player: PlayerService
    // 歌词行跟高精度游标（0.2s tick、带提前量），不读进度条的粗时钟：
    // clock.progress 为省电 0.45s 才更新一次，沉浸歌词读它会滞后约 0.25s。
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor
    @EnvironmentObject private var settings: SettingsManager

    let onClose: () -> Void

    @State private var activeIndex: Int?
    @State private var selectedIndex: Int?
    @State private var nearestIndex: Int?
    @State private var lineCenters: [Int: CGFloat] = [:]
    @State private var isDragging = false
    @State private var suppressesAutoScroll = false
    @State private var scrollSettleTask: Task<Void, Never>?
    @State private var selectionTimeoutTask: Task<Void, Never>?
    /// 判定为横向后就不再滚歌词：横滑不推动歌词，退出播放器由外层的
    /// 歌词分页（NowPlayingLyricsPager）在同一次滑动里判定。
    @State private var horizontalDismiss = false

    var body: some View {
        GeometryReader { geometry in
            Group {
                if let lyrics = player.lyrics, !lyrics.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                Color.clear.frame(height: geometry.size.height / 2)
                                ForEach(lyrics.lines) { line in
                                    lyricLine(
                                        line,
                                        isActive: line.id == activeIndex,
                                        isSelected: line.id == selectedIndex,
                                        availableWidth: geometry.size.width,
                                        flow: settings.playerFlowInk
                                            ? flowSlice(for: line.id, height: geometry.size.height)
                                            : nil
                                    ) {
                                        guard !isLyricsTapSuppressed() else { return }
                                        guard let selectedIndex else {
                                            closeLyrics()
                                            return
                                        }
                                        guard selectedIndex == line.id else {
                                            returnToActiveLine(proxy: proxy)
                                            return
                                        }
                                        selectionTimeoutTask?.cancel()
                                        selectionTimeoutTask = nil
                                        suppressesAutoScroll = true
                                        AppTouchFeedback.perform()
                                        player.seek(to: line.time) {
                                            suppressesAutoScroll = false
                                        }
                                        activeIndex = line.id
                                        self.selectedIndex = nil
                                        nearestIndex = nil
                                    }
                                    .id(line.id)
                                    .background {
                                        GeometryReader { lineGeometry in
                                            Color.clear.preference(
                                                key: MinimalLyricCentersKey.self,
                                                value: [
                                                    line.id: lineGeometry.frame(
                                                        in: .named("immersiveLyrics")
                                                    ).midY
                                                ]
                                            )
                                        }
                                    }
                                }
                                Color.clear.frame(height: geometry.size.height / 2)
                            }
                            .padding(.horizontal, 2)
                        }
                        .coordinateSpace(name: "immersiveLyrics")
                        .mask(edgeMask)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            closeLyrics()
                        }
                        .accessibilityIdentifier("syncedLyricsScroll")
                        .onPreferenceChange(MinimalLyricCentersKey.self) { centers in
                            lineCenters = centers
                            guard isDragging || scrollSettleTask != nil else { return }
                            nearestIndex = nearestLine(
                                to: geometry.size.height / 2,
                                in: centers
                            )
                            guard !isDragging else { return }
                            scheduleScrollSelection(
                                guideY: geometry.size.height / 2,
                                proxy: proxy
                            )
                        }
                        .onAppear {
                            activeIndex = lyricsCursor.activeIndex
                            if let activeIndex {
                                Task { @MainActor in
                                    await Task.yield()
                                    proxy.scrollTo(activeIndex, anchor: .center)
                                }
                            }
                        }
                        .onChange(of: lyricsCursor.activeIndex) { index in
                            guard index != activeIndex else { return }
                            activeIndex = index
                            guard !suppressesAutoScroll,
                                  !isDragging, scrollSettleTask == nil,
                                  selectedIndex == nil, let index else { return }
                            withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38)) {
                                proxy.scrollTo(index, anchor: .center)
                            }
                        }
                        .onChange(of: player.currentTrack?.id) { _ in
                            activeIndex = nil
                            selectedIndex = nil
                            nearestIndex = nil
                            suppressesAutoScroll = false
                            scrollSettleTask?.cancel()
                            scrollSettleTask = nil
                            selectionTimeoutTask?.cancel()
                            selectionTimeoutTask = nil
                        }
                        .scrollDisabled(horizontalDismiss)
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    // 先判方向：横向（允许 ±35° 倾斜）就锁住纵向滚动，
                                    // 否则用户在歌词上横滑会被当成上下翻歌词。
                                    if !horizontalDismiss && !isDragging,
                                       abs(value.translation.width) > 10,
                                       abs(value.translation.width) > abs(value.translation.height) * 1.4 {
                                        horizontalDismiss = true
                                    }
                                    if horizontalDismiss { return }
                                    if !isDragging {
                                        scrollSettleTask?.cancel()
                                        scrollSettleTask = nil
                                        selectionTimeoutTask?.cancel()
                                        selectionTimeoutTask = nil
                                        selectedIndex = nil
                                        isDragging = true
                                    }
                                    nearestIndex = nearestLine(
                                        to: geometry.size.height / 2,
                                        in: lineCenters
                                    )
                                }
                                .onEnded { _ in
                                    if horizontalDismiss {
                                        horizontalDismiss = false
                                        isDragging = false
                                        return
                                    }
                                    isDragging = false
                                    scheduleScrollSelection(
                                        guideY: geometry.size.height / 2,
                                        proxy: proxy
                                    )
                                }
                        )
                        .overlay {
                            selectionGuide(lyrics: lyrics)
                        }
                    }
                } else if player.lyrics?.isInstrumental == true {
                    VStack(spacing: 10) {
                        Image(systemName: "music.quarternote.3")
                            .font(.system(size: 36, weight: .light))
                            .foregroundStyle(.white.opacity(0.4))
                        Text("纯音乐，请欣赏")
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        AppTouchFeedback.perform()
                        closeLyrics()
                    }
                } else if player.isLoadingLyrics {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("暂无歌词")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            closeLyrics()
                        }
                }
            }
        }
        .onDisappear {
            scrollSettleTask?.cancel()
            selectionTimeoutTask?.cancel()
        }
    }

    @ViewBuilder
    private func selectionGuide(lyrics: ParsedLyrics) -> some View {
        let isScrolling = isDragging || scrollSettleTask != nil
        if let index = isScrolling ? nearestIndex : selectedIndex,
           lyrics.lines.indices.contains(index) {
            HStack(spacing: 8) {
                if isScrolling {
                    Canvas { context, size in
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                        context.stroke(
                            path,
                            with: .color(.white.opacity(0.45)),
                            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                        )
                    }
                    .frame(height: 1)
                } else {
                    Spacer()
                }

                Text(Formatters.duration(lyrics.lines[index].time))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
                    .offset(x: 25)
            }
            .padding(.horizontal, 2)
            .allowsHitTesting(false)
        }
    }

    private func nearestLine(to guideY: CGFloat, in centers: [Int: CGFloat]) -> Int? {
        centers.min { abs($0.value - guideY) < abs($1.value - guideY) }?.key
    }

    private func scheduleScrollSelection(guideY: CGFloat, proxy: ScrollViewProxy) {
        scrollSettleTask?.cancel()
        // ponytail: iOS 16 has no scroll phase API; replace with onScrollPhaseChange
        // when the deployment target reaches iOS 18.
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let selection = nearestLine(to: guideY, in: lineCenters) ?? nearestIndex
            selectedIndex = selection
            nearestIndex = selection
            scrollSettleTask = nil
            guard let selection else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                proxy.scrollTo(selection, anchor: .center)
            }
            scheduleSelectionTimeout(proxy: proxy)
        }
    }

    private func scheduleSelectionTimeout(proxy: ScrollViewProxy) {
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, selectedIndex != nil else { return }
            returnToActiveLine(proxy: proxy)
        }
    }

    private func returnToActiveLine(proxy: ScrollViewProxy) {
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = nil
        selectedIndex = nil
        nearestIndex = nil
        guard let activeIndex else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
            proxy.scrollTo(activeIndex, anchor: .center)
        }
    }

    private func closeLyrics() {
        scrollSettleTask?.cancel()
        scrollSettleTask = nil
        selectionTimeoutTask?.cancel()
        selectionTimeoutTask = nil
        selectedIndex = nil
        nearestIndex = nil
        isDragging = false
        onClose()
    }

    private var edgeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 流光：按「当前视口里的行」从起始色到末尾色铺开，
    /// 横屏这套精简歌词以前没接这个开关，所以只有竖屏能看到渐变。
    private func flowSlice(for id: Int, height: CGFloat) -> LyricFlowSlice {
        let ordered = lineCenters.keys.sorted { (lineCenters[$0] ?? 0) < (lineCenters[$1] ?? 0) }
        let visible = ordered.filter {
            guard let center = lineCenters[$0] else { return false }
            return center >= -24 && center <= height + 24
        }
        guard let index = visible.firstIndex(of: id), visible.count > 1 else {
            return settings.flowRamp.slice(at: 0)
        }
        return settings.flowRamp.slice(at: Double(index) / Double(visible.count - 1))
    }

    private func lyricLine(
        _ line: LyricLine,
        isActive: Bool,
        isSelected: Bool,
        availableWidth: CGFloat,
        flow: LyricFlowSlice?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: settings.lyricsAlignment.frameAlignment.horizontal, spacing: 3) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.7 : 0.35))
                        .fixedSize(horizontal: false, vertical: true)
                        .scaleEffect(isActive ? 1.02 : 12.0 / 13.0, anchor: settings.lyricsAlignment.scaleAnchor)
                }

                LyricMainText(
                    line: line, isActive: isActive,
                    size: 17, weight: .bold,
                    verbatim: settings.verbatimLyrics,
                    alignment: settings.lyricsAlignment.nsTextAlignment,
                    flow: flow
                )
                .background { if isActive { ActiveLyricPosition(lineID: line.id) } }
                    .fixedSize(horizontal: false, vertical: true)
                    .scaleEffect(isActive ? 1.02 : 16.0 / 17.0, anchor: settings.lyricsAlignment.scaleAnchor)

                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.7 : 0.35))
                        .fixedSize(horizontal: false, vertical: true)
                        .scaleEffect(isActive ? 1.02 : 12.0 / 13.0, anchor: settings.lyricsAlignment.scaleAnchor)
                }
            }
            .multilineTextAlignment(settings.lyricsAlignment.textAlignment)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: settings.lyricsAlignment.frameAlignment)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.white.opacity(isSelected ? 0.14 : 0))
            )
            .contentShape(Rectangle())
            .padding(.trailing, availableWidth * (1 - 1 / 1.02))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(.spring(response: 0.28, dampingFraction: 0.9), value: isActive)
        .animation(.easeOut(duration: 0.18), value: isSelected)
    }
}

private struct MinimalLyricCentersKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

// MARK: - Minimal track info row

private struct MinimalTrackInfoRow: View {
    @AppStorage("player.artworkFlow") private var artworkFlow = true
    #if os(iOS)
    @AppStorage("customGlass") private var customGlass = false
    @Environment(\.editRepeatCount) private var editRepeatCount
    @Environment(\.openLogin) private var openLogin
    #endif
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    @State private var showAddToPlaylist = false
    @State private var commentsTrack: Track?
    @State private var showLyricSize = false
    @State private var showBottomActionsSettings = false
    @State private var airPlayRequest = 0
    let onOpenDestination: (Destination) -> Void
    let onOpenSoundEffects: () -> Void
    var metadataOnly = false
    var actionsOnly = false

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        SoundEffectsButton(
                            action: onOpenSoundEffects,
                            diameter: 44,
                            glyphSize: 18,
                            showsBackground: false
                        )
                        moreMenu(for: track)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let track = player.currentTrack {
                        favoriteButton(for: track)
                        SoundEffectsButton(
                            action: onOpenSoundEffects,
                            diameter: 44,
                            glyphSize: 18,
                            showsBackground: false
                        )
                        moreMenu(for: track)
                    }
                }
            }
        }
        .addToPlaylistPicker(isPresented: $showAddToPlaylist) {
            player.currentTrack.map { AddToPlaylistSheet(track: $0) }
        }
        .sheet(isPresented: $showLyricSize) {
            LyricSizeSheet()
        }
        .sheet(isPresented: $showBottomActionsSettings) {
            NavigationStack {
                PlayerBottomActionsSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showBottomActionsSettings = false }
                        }
                    }
            }
            .environmentObject(settings)
        }
        .sheet(item: $commentsTrack) { track in
            SongCommentsView(track: track)
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            HStack(spacing: 6) {
                MarqueeText(
                    text: player.currentTrack?.name ?? "",
                    fontSize: 17,
                    fontWeight: .bold,
                    tint: PlatformColor.white,
                    hugsText: true
                )
                .frame(height: 21)
                .layoutPriority(1)
                if player.currentTrack?.fee == 1 {
                    VIPBadge()
                }
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: .footnote,
                    color: .white.opacity(0.62),
                    scrolls: true,
                    centerWhenFitting: textAlignment == .center,
                    platformFont: .preferredFont(forTextStyle: .footnote),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    private func favoriteButton(for track: Track) -> some View {
        let liked = account.isLiked(track)
        return FavoriteAccountButton(track: track) {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(liked ? Theme.heartColor : .white.opacity(0.88))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(liked ? "取消收藏" : "收藏")
        .accessibilityIdentifier("immersiveFavoriteButton")
    }

    @ViewBuilder
    private func moreMenu(for track: Track) -> some View {
        #if os(iOS)
        if #unavailable(iOS 26.0), !customGlass {
            IOSLegacyPlayerMoreMenuButton(config: .init(
                track: track,
                player: player,
                account: account,
                settings: settings,
                artworkFlow: $artworkFlow,
                showsBottomActions: true,
                showsAirPlay: true,
                showsPlaybackMode: false,
                onComments: { commentsTrack = track },
                onLyricSize: { showLyricSize = true },
                onBottomActions: { showBottomActionsSettings = true },
                onAddToPlaylist: { showAddToPlaylist = true },
                onSoundEffects: nil,
                onAirPlay: { airPlayRequest += 1 },
                onEditRepeatCount: editRepeatCount,
                onOpenLogin: openLogin,
                symbolSize: 22,
                symbolWeight: .medium,
                tintColor: UIColor.white.withAlphaComponent(0.88)
            ))
            .frame(width: 44, height: 44)
            .background {
                RoutePickerButton(
                    diameter: 1, glyphSize: 1, request: airPlayRequest,
                    tint: .clear, background: .clear
                )
                .opacity(0.01)
            }
        } else {
            minimalSwiftUIMoreMenu(for: track)
        }
        #else
        minimalSwiftUIMoreMenu(for: track)
        #endif
    }

    private func minimalSwiftUIMoreMenu(for track: Track) -> some View {
        PlayerMoreMenu(title: track.name) {
            SongCommentsMenuButton(track: track, showsIcons: true) {
                commentsTrack = track
            }
            #if os(iOS)
            PlaybackSourceMenu()
            #endif
            PlayerSubmenu {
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
            PlayerSubmenu {
                Button {
                    showLyricSize = true
                } label: {
                    Label("歌词显示", systemImage: "textformat.size")
                }
                Button {
                    showBottomActionsSettings = true
                } label: {
                    Label("底部常用功能", systemImage: "slider.horizontal.3")
                }
                Toggle(isOn: $settings.appleMusicPlayerEnabled) {
                    Label("Apple Music 播放器", systemImage: "music.note")
                }
                Toggle(isOn: $artworkFlow) {
                    Label("背景流光", systemImage: "sparkles")
                }
                Toggle(isOn: $settings.hideTransportWhilePlaying) {
                    Label("播放时收起操控栏", systemImage: "rectangle.compress.vertical")
                }
            } label: {
                Label("美化", systemImage: "sparkles")
            }
            TrackDownloadActions(track: track, showsIcons: true)
            Divider()
            Button {
                airPlayRequest += 1
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }


            Button {
                showAddToPlaylist = true
            } label: {
                Label("加入歌单…", systemImage: "music.note.list")
            }

            Divider()

            #if os(iOS)
            SleepTimerMenu(player: player)
            #endif

        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        #if os(iOS)
        // Let the native menu animate from a stable source frame.
        .buttonStyle(.plain)
        #else
        .buttonStyle(.pressable)
        #endif
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("immersiveMoreMenu")
        .background {
            RoutePickerButton(
                diameter: 1, glyphSize: 1, request: airPlayRequest,
                tint: .clear, background: .clear
            )
            .opacity(0.01)
        }
    }
}

private struct MinimalTransportControls: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Binding var showQueue: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("播放列表")
            .accessibilityIdentifier("immersivePlaylistButton")
                .frame(maxWidth: .infinity)

            if player.isFMMode || player.isStyleRadioMode {
                if let track = player.currentTrack {
                    let liked = account.isLiked(track)
                    FavoriteAccountButton(track: track) {
                        Image(systemName: liked ? "heart.fill" : "heart")
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle(liked ? Theme.heartColor : .white)
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(liked ? "取消收藏" : "收藏")
                } else {
                    Image(systemName: "heart")
                        .font(.system(size: 25, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.35))
                        .frame(maxWidth: .infinity, minHeight: 58)
                }
            } else {
                Button(action: player.previous) {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 25, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 58)
                }
                .accessibilityLabel("上一首")
            }

            Button(action: player.togglePlayPause) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 38, weight: .bold))
                    .contentTransition(.opacity)
                    .frame(maxWidth: .infinity, minHeight: 64)
            }
            .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

            Button(action: player.next) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 58)
            }
            .accessibilityLabel("下一首")

            playbackModeButton
                .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .buttonStyle(.pressable)
    }

    @ViewBuilder
    private var playbackModeButton: some View {
        if player.isFMMode {
            Color.clear
                .frame(height: 44)
        } else {
            Button(action: player.cyclePlaybackMode) {
                Image(systemName: playbackModeIcon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(playbackModeTint)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playbackModeLabel)
        }
    }

    private var playbackModeIcon: String {
        if player.shuffleEnabled { return "shuffle" }
        switch player.repeatMode {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var playbackModeTint: Color {
        (player.shuffleEnabled || player.repeatMode != .off)
            ? Theme.accent
            : .white.opacity(0.88)
    }

    private var playbackModeLabel: LocalizedStringKey {
        if player.shuffleEnabled { return "随机播放" }
        switch player.repeatMode {
        case .off, .all: return "列表循环"
        case .one: return "单曲循环"
        }
    }
}


#endif
