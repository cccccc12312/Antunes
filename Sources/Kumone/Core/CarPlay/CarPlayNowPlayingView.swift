#if os(iOS)
import SwiftUI

/// CarPlay 车机双栏播放页：
/// 左侧：封面、歌名、歌手—专辑、进度条、操作栏（收藏 / 上一首 / 播放暂停 / 下一首 / 播放方式 / 操作列表）；
/// 右侧：同步滚动歌词（点击可跳转）。
struct CarPlayNowPlayingView: View {
    @ObservedObject private var player = PlayerService.shared
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var clock = PlayerService.shared.clock

    let onDismiss: () -> Void
    let onOpenQueue: () -> Void
    let onOpenMoreMenu: () -> Void

    @State private var isDraggingSlider = false
    @State private var dragSeconds: Double = 0

    private var track: Track? { player.currentTrack }
    private var totalDuration: Double { max(1, player.duration > 0 ? player.duration : (track?.duration ?? 1)) }
    private var displaySeconds: Double { isDraggingSlider ? dragSeconds : min(totalDuration, max(0, clock.progress)) }
    private var isLiked: Bool { track.map { account.isLiked($0) } ?? false }

    private var playModeIcon: String {
        if player.repeatMode == .one { return "repeat.1" }
        return player.shuffleEnabled ? "shuffle" : "repeat"
    }

    var body: some View {
        GeometryReader { geo in
            let leftWidth = min(geo.size.width * 0.48, 440)
            let coverSide = min(max(132, geo.size.height * 0.44), leftWidth - 72)

            ZStack {
                backgroundLayer
                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 20)
                        .padding(.top, 12)

                    HStack(alignment: .center, spacing: 24) {
                        leftColumn(coverSide: coverSide)
                            .frame(width: leftWidth)

                        rightLyricsColumn
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 18)
                }
            }
            .foregroundStyle(.white)
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Background

    private var backgroundLayer: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.12, blue: 0.22), Color(red: 0.04, green: 0.06, blue: 0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let url = track?.album.picUrl?.resizedImageURL(320) {
                CachedAsyncImage(url: url, animated: false) {
                    Color.clear
                }
                .scaledToFill()
                .blur(radius: 56)
                .opacity(0.42)
                .clipped()
            }
            Color.black.opacity(0.36)
        }
        .ignoresSafeArea()
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack {
            Button(action: onDismiss) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            Spacer()

            Button(action: onOpenQueue) {
                Image(systemName: "list.bullet")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("播放列表")
        }
    }

    // MARK: - Left Column

    private func leftColumn(coverSide: CGFloat) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 4)

            // 封面
            Group {
                if let url = track?.album.picUrl?.resizedImageURL(600) {
                    CachedAsyncImage(url: url, animated: false) {
                        coverPlaceholder
                    }
                } else {
                    coverPlaceholder
                }
            }
            .frame(width: coverSide, height: coverSide)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.45), radius: 22, y: 10)

            // 歌名 / 歌手 — 专辑
            VStack(spacing: 4) {
                Text(track?.name ?? "未在播放")
                    .font(.system(size: 20, weight: .bold))
                    .lineLimit(1)
                Text(subtitleText)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)

            // 进度条
            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { displaySeconds },
                        set: { newValue in
                            isDraggingSlider = true
                            dragSeconds = newValue
                        }
                    ),
                    in: 0...totalDuration,
                    onEditingChanged: { editing in
                        if !editing {
                            isDraggingSlider = false
                            player.seek(to: dragSeconds)
                        }
                    }
                )
                .tint(.white)

                HStack {
                    Text(Formatters.duration(displaySeconds))
                    Spacer()
                    Text(Formatters.duration(totalDuration))
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.58))
            }
            .padding(.horizontal, 8)

            // 操作栏：收藏、上一首、播放/暂停、下一首、播放方式、操作列表
            HStack(spacing: 12) {
                circleAction(
                    symbol: isLiked ? "heart.fill" : "heart",
                    tint: isLiked ? Theme.heartColor : .white,
                    label: isLiked ? "取消收藏" : "收藏"
                ) {
                    guard let track else { return }
                    Task { await account.toggleLike(track: track, chooseAccount: false) }
                }
                .disabled(track == nil)

                circleAction(symbol: "backward.fill", label: "上一首") {
                    player.previous()
                }
                .disabled(player.isFMMode)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 56, height: 56)
                        .background(.white, in: Circle())
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                circleAction(symbol: "forward.fill", label: "下一首") {
                    player.next()
                }

                circleAction(symbol: playModeIcon, label: "播放方式") {
                    player.cyclePlaybackMode()
                }
                .disabled(player.isFMMode || player.isStyleRadioMode)

                circleAction(symbol: "ellipsis", label: "更多操作", action: onOpenMoreMenu)
                    .disabled(track == nil)
            }
            .padding(.top, 2)

            Spacer(minLength: 4)
        }
    }

    private var subtitleText: String {
        guard let track else { return "选择一首歌曲开始播放" }
        let parts = [track.artistNames, track.album.name].filter { !$0.isEmpty }
        return parts.joined(separator: " — ")
    }

    private var coverPlaceholder: some View {
        ZStack {
            Color.white.opacity(0.08)
            Image(systemName: "music.note")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    private func circleAction(symbol: String, tint: Color = .white, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
                .background(.white.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Right Lyrics Column

    private var rightLyricsColumn: some View {
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            Color.clear.frame(height: 64)
                            ForEach(lyrics.lines) { line in
                                let isActive = line.id == cursor.activeIndex
                                Button {
                                    player.seek(to: line.time)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(line.text)
                                            .font(.system(size: isActive ? 22 : 17, weight: isActive ? .bold : .medium))
                                            .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.42))
                                            .multilineTextAlignment(.leading)
                                        if settings.showLyricsTranslation, let trans = line.translation, !trans.isEmpty {
                                            Text(trans)
                                                .font(.system(size: isActive ? 15 : 13, weight: .regular))
                                                .foregroundStyle(.white.opacity(isActive ? 0.78 : 0.30))
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 2)
                                }
                                .buttonStyle(.plain)
                                .id(line.id)
                            }
                            Color.clear.frame(height: 84)
                        }
                        .padding(.horizontal, 8)
                    }
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.14),
                                .init(color: .black, location: 0.86),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .onAppear {
                        if let idx = cursor.activeIndex {
                            DispatchQueue.main.async {
                                proxy.scrollTo(idx, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: cursor.activeIndex) { idx in
                        guard let idx else { return }
                        withAnimation(.easeInOut(duration: 0.32)) {
                            proxy.scrollTo(idx, anchor: .center)
                        }
                    }
                }
            } else if player.lyrics?.isInstrumental == true {
                Text("纯音乐，请欣赏")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if player.isLoadingLyrics {
                ProgressView()
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("暂无歌词")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
#endif
