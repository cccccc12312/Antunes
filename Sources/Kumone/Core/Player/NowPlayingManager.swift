import AVFoundation
import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
///
/// iOS 端同时存在 `AVPlayer`（MP3/M4A）与 `AVAudioEngine`（无损 FLAC）两路音频后端：
/// `MPNowPlayingSession` 只能绑定 `AVPlayer`，一旦创建就会在系统 `MediaRemote` 中残留独立会话，
/// 导致控制中心与锁屏/通知中心分别读取不同中心而出现歌名/状态分裂。
/// 因此双平台统一只发布到进程级唯一的 `MPNowPlayingInfoCenter.default()` 与 `MPRemoteCommandCenter.shared()`，
/// 从根源保证控制中心、锁屏、通知中心与软件内播放器 100% 同步。
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var currentTrackID: Int?
    private var artworkTask: Task<Void, Never>?
    private var artworkURL: URL?
    private weak var installedImage: PlatformImage?
    private var artworkRevision = 0
    private var firstArtworkWait: Task<Void, Never>?
    #if os(iOS)
    private var movieFallback: Task<Void, Never>?
    #endif

    // 切歌时进度、歌词、播放状态也可能抢先发布，统一等首张本地封面。
    private func publishInfo() {
        guard firstArtworkWait == nil else { return }
        infoCenter.nowPlayingInfo = info
    }

    private func cancelArtworkRequest() {
        artworkRevision &+= 1
        installedImage = nil
        #if os(iOS)
        movieFallback?.cancel()
        movieFallback = nil
        #endif
        artworkTask?.cancel()
        artworkTask = nil
        firstArtworkWait?.cancel()
        firstArtworkWait = nil
    }

    private func installCover(_ image: PlatformImage) {
        firstArtworkWait?.cancel()
        firstArtworkWait = nil
        installedImage = image
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    #if os(iOS)
    /// Full-screen artwork shown by the system (iOS 26+). The generated
    /// lock-screen movie takes priority over the Apple Music motion cover.
    private enum AnimatedArtworkSource: Equatable { case lockScreenCover, motionCover }
    private var animatedArtworkTask: Task<Void, Never>?
    private var animatedArtworkTrackID: Int?
    private var animatedArtworkSource: AnimatedArtworkSource?
    #endif
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var lyricCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    /// Keep the original metadata available when the system card switches modes.
    private var artistLine = ""
    private var songTitle = ""
    private var lastSungLine = ""

    private var infoCenter: MPNowPlayingInfoCenter { .default() }
    private var commandCenter: MPRemoteCommandCenter { .shared() }

    private var receivingCommands = false
    private init() {}

    func controls(_ candidate: PlayerService) -> Bool { player === candidate }

    func attach(to player: PlayerService) {
        if self.player === player { return }
        if self.player != nil {
            // 双播放器切到另一首时，接下来会同步调用 updateMetadata，避免先发空卡片。
            if player.currentTrack == nil { clear() } else { currentTrackID = nil }
        }
        self.player = player
        #if os(iOS)
        player.prepareNextLockScreenCover()
        if !receivingCommands { UIApplication.shared.beginReceivingRemoteControlEvents(); receivingCommands = true }
        #endif
        registerRemoteCommands(for: player)

        lyricCancellables.removeAll()
        // A `@Published` property emits *before* it is written, so reading the
        // cursor straight from this sink would paint the line that just ended:
        // exactly one line behind the app. The main-queue hop reads the stored
        // value instead, at the same moment the lyric view repaints.
        player.lyricsCursor.$activeIndex
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshSungLine() }
            .store(in: &lyricCancellables)

        // 实时监听软件内播放/暂停状态变化，确保控制中心、锁屏与软件内按钮绝不错位。
        player.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self, let player = self.player, !self.info.isEmpty else { return }
                let elapsed = player.progress
                self.info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
                self.info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
                self.publishInfo()
                self.infoCenter.playbackState = playing ? .playing : .paused
            }
            .store(in: &lyricCancellables)

        #if os(iOS)
        SettingsManager.shared.$systemPlayerLyricsEnabled
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // Paused tracks may not receive another cursor change.
                self?.carTitle = nil
                self?.carSample = -.infinity
                self?.lastSungLine = ""
                self?.refreshSungLine()
            }
            .store(in: &lyricCancellables)
        SettingsManager.shared.$motionCoverEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.animatedArtworkSettingChanged() }
            .store(in: &lyricCancellables)
        SettingsManager.shared.$lockScreenArtworkEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.animatedArtworkSettingChanged() }
            .store(in: &lyricCancellables)
        #endif
    }

    private var showsSystemLyrics: Bool {
        #if os(iOS)
        SettingsManager.shared.systemPlayerLyricsEnabled
        #else
        true
        #endif
    }

    /// The line being sung, or empty between lines and before the lyrics load.
    private func sungLine() -> String {
        guard showsSystemLyrics, let player, let lyrics = player.lyrics,
              let index = player.lyricsCursor.activeIndex,
              lyrics.lines.indices.contains(index) else { return "" }
        return lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if os(iOS)
    private weak var carWindow: UIWindow?
    private var carLyricsActive = false
    private var carLine: (text: String, width: CGFloat, frames: [String])?
    private var carSample: TimeInterval = -.infinity
    private var carTitle: String?

    func setCarLyricsWindow(_ window: UIWindow?, active: Bool) {
        carLyricsActive = active
        carWindow = window
        carLine = nil
        carTitle = nil
        carSample = -.infinity
        refreshSungLine()
    }

    // CarPlay 没有公开标题框的尺寸。按可用宽度为专辑图、边距留空，按实际字形宽度切窗。
    private func lyricWindows(_ text: String, width: CGFloat) -> [String] {
        let font = UIFont.systemFont(ofSize: 22, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        guard (text as NSString).size(withAttributes: attrs).width > width else { return [text] }
        let letters = Array(text)
        let widths = letters.map { (String($0) as NSString).size(withAttributes: attrs).width }
        var frames: [String] = []
        var end = 0, used: CGFloat = 0
        for start in letters.indices {
            while end < letters.count && (end == start || used + widths[end] <= width) {
                used += widths[end]
                end += 1
            }
            if !letters[start].isWhitespace || end == letters.count {
                frames.append(String(letters[start..<end]))
            }
            if end == letters.count { break }
            used -= widths[start]
        }
        return frames
    }

    func advanceCarLyrics(at seconds: TimeInterval) {
        guard carLyricsActive, !info.isEmpty, showsSystemLyrics, let player, player.currentTrack?.id == currentTrackID,
              let lines = player.lyrics?.lines, let i = player.lyricsCursor.activeIndex,
              lines.indices.contains(i), seconds.isFinite else { return }
        let line = lines[i]
        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text == lastSungLine && seconds >= carSample && seconds - carSample < 0.24 { return }
        carSample = seconds
        let available = carWindow.map { $0.bounds.width - $0.safeAreaInsets.left - $0.safeAreaInsets.right } ?? 0
        let width = max(132, (available > 0 ? available : 480) * 0.48 - 18)
        if carLine?.text != text || carLine?.width != width {
            carLine = (text, width, lyricWindows(text, width: width))
        }
        guard let frames = carLine?.frames, !frames.isEmpty else { return }
        let span = max(0.25, line.end - line.time)
        let fraction = min(1, max(0, ((seconds - line.time) / span - 0.10) / 0.76))
        let frame = frames[Int((fraction * Double(frames.count - 1)).rounded())]
        guard frame != carTitle || text != lastSungLine else { return }
        carTitle = frame
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, seconds)
        push(line: text)
    }
    #endif

    /// 大标题槽位：正在唱的那句歌词；没有歌词时回到歌名。
    private var titleLine: String {
        guard showsSystemLyrics, !lastSungLine.isEmpty else { return songTitle }
        #if os(iOS)
        if carLyricsActive, carLine?.text == lastSungLine, let carTitle { return carTitle }
        #endif
        return lastSungLine
    }

    /// 小字槽位：歌名 — 作者（破折号与字号等宽，系统播放器里最像一条横线）。歌词占了标题之后，这里要能认出是哪首歌。
    private var subtitle: String {
        guard showsSystemLyrics else { return artistLine }
        switch (songTitle.isEmpty, artistLine.isEmpty) {
        case (true, true): return ""
        case (true, false): return artistLine
        case (false, true): return songTitle
        default: return "\(songTitle) — \(artistLine)"
        }
    }

    /// Keep the previous lyric across instrumental gaps until the track or mode changes.
    private func refreshSungLine() {
        #if os(iOS)
        if carLyricsActive, let player, carTitle == nil || carLine?.text != sungLine() {
            advanceCarLyrics(at: player.progress)
        }
        #endif
        push(line: sungLine())
    }

    private func push(line: String) {
        if !line.isEmpty { lastSungLine = line }
        guard !info.isEmpty else { return }
        let title = titleLine, artist = subtitle
        guard info[MPMediaItemPropertyTitle] as? String != title
                || info[MPMediaItemPropertyArtist] as? String != artist else { return }
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = artist
        publishInfo()
    }

    private func registerRemoteCommands(for player: PlayerService) {
        playbackStateCancellables.removeAll()
        let center = commandCenter

        for cmd in [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.nextTrackCommand,
            center.previousTrackCommand,
            center.changePlaybackPositionCommand,
            center.likeCommand,
            center.changeShuffleModeCommand,
            center.changeRepeatModeCommand,
        ] {
            cmd.removeTarget(nil)
        }

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢", bundle: AppLanguage.bundle)
        center.likeCommand.localizedShortTitle = String(localized: "喜欢", bundle: AppLanguage.bundle)
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(track: track, chooseAccount: false)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track (#83, #87).
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false

        center.changeShuffleModeCommand.isEnabled = true
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }

        center.changeRepeatModeCommand.isEnabled = true
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            #if os(iOS)
            if let target { player.applyPlaybackMode(target == .one ? .loopOne : .loopAll) }
            #else
            if let target, player.repeatMode != target { player.repeatMode = target }
            #endif
            return .success
        }

        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)


        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            commandCenter.likeCommand.isActive = false
            return
        }
        commandCenter.likeCommand.isActive =
            AccountStore.shared.isLiked(track)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        let playing = player?.isPlaying ?? false
        let elapsed = max(0, player?.progress ?? 0)
        let url: URL? = track.album.picUrl.flatMap { $0.isEmpty ? nil : $0.resizedImageURL(1024) }
        let sameTrack = currentTrackID == track.id && !info.isEmpty && (url == nil || artworkURL == url)

        artistLine = track.artistNames
        songTitle = track.name
        let currentSung = sungLine()
        if !sameTrack {
            lastSungLine = currentSung
            #if os(iOS)
            carLine = nil
            carTitle = nil
            carSample = -.infinity
            #endif
        } else if !currentSung.isEmpty {
            lastSungLine = currentSung
        }
        currentTrackID = track.id

        // 同一首歌中途补齐精确时长（如流式 FLAC 首包到达）时原位更新，
        // 不清空已加载的封面、当前进度与实际播放/暂停状态。
        if sameTrack {
            info[MPMediaItemPropertyTitle] = titleLine
            info[MPMediaItemPropertyArtist] = subtitle
            info[MPMediaItemPropertyAlbumTitle] = track.album.name
            if duration > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = duration
            }
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
            info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
            publishInfo()
            infoCenter.playbackState = playing ? .playing : .paused
            refreshLikeState()
            #if os(iOS)
            if animatedArtworkTrackID != track.id && animatedArtworkTask == nil {
                refreshAnimatedArtwork(for: track)
            }
            #endif
            if info[MPMediaItemPropertyArtwork] != nil || artworkTask != nil { return }
        } else {
            cancelArtworkRequest()
            artworkURL = url
            #if os(iOS)
            animatedArtworkTask?.cancel()
            animatedArtworkTask = nil
            animatedArtworkTrackID = nil
            animatedArtworkSource = nil
            #endif
            info = [
                MPMediaItemPropertyTitle: titleLine,
                MPMediaItemPropertyArtist: subtitle,
                MPMediaItemPropertyAlbumTitle: track.album.name,
                MPMediaItemPropertyPlaybackDuration: max(0, duration),
                MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
                MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
                MPNowPlayingInfoPropertyIsLiveStream: false,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            ]
            #if os(iOS)
            if let url {
                if let cached = ImageCache.shared.cachedPreview(for: url) ?? LockScreenArtworkStore.shared.cachedSquare(for: url) {
                    installCover(cached)
                } else {
                    // 不阻塞音频，也不让网络取图拖住锁屏。磁盘命中时提前结束等待。
                    let revision = artworkRevision
                    firstArtworkWait = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                        guard let self, self.artworkRevision == revision else { return }
                        self.firstArtworkWait = nil
                        self.publishInfo()
                    }
                }
            }
            refreshAnimatedArtwork(for: track, publish: false)
            #endif
            publishInfo()
            infoCenter.playbackState = playing ? .playing : .paused
            refreshLikeState()
        }

        guard let url = artworkURL else { return }
        #if os(iOS)
        if let exact = ImageCache.shared.memoryImage(for: url) {
            if installedImage !== exact { installCover(exact); publishInfo() }
            return
        }
        #endif
        let revision = artworkRevision
        artworkTask = Task { [weak self] in
            guard !Task.isCancelled, self?.artworkRevision == revision else { return }
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.artworkRevision == revision else { return }
                guard self.installedImage !== image else { return }
                self.installCover(image)
                self.publishInfo()
            }
            #if os(iOS)
            // 与原图磁盘读取并行。首帧晚到时不可替换已经发布的原图。
            if self?.firstArtworkWait != nil, SettingsManager.shared.lockScreenArtworkEnabled {
                self?.movieFallback = Task { [weak self] in
                    guard !Task.isCancelled, LockScreenArtworkStore.shared.cached(for: track) != nil,
                          let preview = await LockScreenArtworkStore.shared.preview(for: url),
                          let self, !Task.isCancelled, self.artworkRevision == revision,
                          self.installedImage == nil,
                          let square = LockScreenArtworkStore.square(from: preview) else { return }
                    apply(square)
                }
            }
            #endif
            guard !Task.isCancelled else { return }
            let image = await ImageCache.shared.image(for: url, onCachedImage: apply)
            guard let self, !Task.isCancelled, self.artworkRevision == revision else { return }
            self.artworkTask = nil
            if let image { apply(image) }
        }
    }

    /// iOS extrapolates elapsed time from the rate. Keep lyric/artwork updates current
    /// without resending the entire lock-screen card on every progress sample.
    func sampleElapsed(_ elapsed: TimeInterval, rate: Double) {
        #if os(iOS)
        guard !info.isEmpty else { return }
        if info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == rate {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
            return
        }
        #endif
        updateElapsed(elapsed, rate: rate)
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        guard !info.isEmpty else { return }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, elapsed)
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        publishInfo()
        infoCenter.playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        cancelArtworkRequest()
        artworkURL = nil
        #if os(iOS)
        LockScreenArtworkStore.shared.prepareNext(nil)
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackID = nil
        animatedArtworkSource = nil
        #endif
        currentTrackID = nil
        info = [:]
        artistLine = ""
        songTitle = ""
        lastSungLine = ""
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
        commandCenter.likeCommand.isActive = false
    }

    #if os(iOS)
    /// Generated lock-screen art is opt-in and takes precedence; otherwise the
    /// existing Apple Music motion cover remains the animated artwork source.
    private var preferredAnimatedArtworkSource: AnimatedArtworkSource? {
        let settings = SettingsManager.shared
        if settings.lockScreenArtworkEnabled { return .lockScreenCover }
        if settings.motionCoverEnabled { return .motionCover }
        return nil
    }

    private func animatedArtworkSettingChanged() {
        player?.prepareNextLockScreenCover()
        guard let track = player?.currentTrack, !info.isEmpty else {
            clearAnimatedArtwork(updateInfoCenter: true)
            return
        }
        refreshAnimatedArtwork(for: track)
    }

    private func clearAnimatedArtwork(updateInfoCenter: Bool) {
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackID = nil
        animatedArtworkSource = nil
        if #available(iOS 26.0, *) {
            info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
            info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
            if updateInfoCenter && !info.isEmpty {
                publishInfo()
            }
        }
    }

    private func refreshAnimatedArtwork(for track: Track, publish: Bool = true) {
        guard #available(iOS 26.0, *) else { return }
        let supportedKeys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard !supportedKeys.isEmpty else {
            clearAnimatedArtwork(updateInfoCenter: publish)
            return
        }

        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        animatedArtworkTrackID = nil
        animatedArtworkSource = nil
        // Never leave artwork from the previously selected source attached
        // while the new source is still loading (or if it turns out to fail).
        info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        info.removeValue(forKey: MPNowPlayingInfoProperty1x1AnimatedArtwork)
        defer { if publish && !info.isEmpty { publishInfo() } }
        guard let source = preferredAnimatedArtworkSource else { return }
        // 首次发布曲目信息时即注册 3:4 封面，系统可在视频编码期间请求竖版预览。
        if source == .lockScreenCover, supportedKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork),
           let url = track.album.picUrl?.resizedImageURL(1024) {
            let key = MPNowPlayingInfoProperty3x4AnimatedArtwork
            let preview = LockScreenArtworkStore.shared.cachedPreview(for: url)
            info[key] = MPMediaItemAnimatedArtwork(
                artworkID: "lock-\(track.id)-\(LockScreenArtworkStore.cacheKey(for: url))",
                previewImageRequestHandler: { _, completion in
                    if let preview { completion(preview); return }
                    Task { @MainActor in
                        completion(await LockScreenArtworkStore.shared.preview(for: url))
                    }
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    Task { @MainActor in
                        completion(await LockScreenArtworkStore.shared.video(for: track))
                    }
                })
            animatedArtworkTrackID = track.id
            animatedArtworkSource = source
            return
        }
        let expectedTrackID = track.id
        animatedArtworkTask = Task { [weak self] in
            let videoURL: URL?
            switch source {
            case .lockScreenCover:
                videoURL = await LockScreenArtworkStore.shared.video(for: track)
            case .motionCover:
                if MotionCoverStore.shared.cached(for: track) == nil {
                    guard (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
                }
                guard !Task.isCancelled else { return }
                videoURL = await MotionCoverStore.shared.video(for: track)
            }
            guard !Task.isCancelled else { return }
            guard let videoURL else {
                await MainActor.run {
                    guard let self, self.currentTrackID == expectedTrackID else { return }
                    self.animatedArtworkTask = nil
                }
                return
            }
            let extracted = await Self.extractMotionArtworkAsset(from: videoURL)
            guard let self, !Task.isCancelled else { return }
            if self.currentTrackID == expectedTrackID {
                self.animatedArtworkTask = nil
            }
            guard let extracted,
                  self.currentTrackID == expectedTrackID,
                  self.preferredAnimatedArtworkSource == source,
                  !self.info.isEmpty else { return }

            let key: String
            let otherKey: String
            // Generated lock-screen artwork uses iOS 26's native 3:4 movie
            // format. Keep the nearest-slot fallback for downloaded square
            // motion covers as well.
            if abs(extracted.ratio - 0.75) <= abs(extracted.ratio - 1.0) {
                key = MPNowPlayingInfoProperty3x4AnimatedArtwork
                otherKey = MPNowPlayingInfoProperty1x1AnimatedArtwork
            } else {
                key = MPNowPlayingInfoProperty1x1AnimatedArtwork
                otherKey = MPNowPlayingInfoProperty3x4AnimatedArtwork
            }
            guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(key) else { return }

            let preview = extracted.preview
            let animatedArtwork = MPMediaItemAnimatedArtwork(
                artworkID: "\(videoURL.lastPathComponent)-\(key)",
                previewImageRequestHandler: { _, completion in
                    completion(preview)
                },
                videoAssetFileURLRequestHandler: { _, completion in
                    completion(FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil)
                }
            )
            self.info.removeValue(forKey: otherKey)
            self.info[key] = animatedArtwork
            self.animatedArtworkTrackID = expectedTrackID
            self.animatedArtworkSource = source
            self.publishInfo()
        }
    }

    nonisolated private static func extractMotionArtworkAsset(from url: URL) async -> (ratio: CGFloat, preview: UIImage)? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first,
              let (naturalSize, preferredTransform) = try? await track.load(.naturalSize, .preferredTransform) else {
            return nil
        }
        let transformed = naturalSize.applying(preferredTransform)
        let width = abs(transformed.width)
        let height = abs(transformed.height)
        guard width > 0, height > 0 else { return nil }
        let ratio = width / height

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        var cgImage: CGImage?
        for time in [CMTime.zero, CMTime(seconds: 0.5, preferredTimescale: 600)] {
            if let result = try? await generator.image(at: time) {
                cgImage = result.image
                break
            }
        }
        guard let cgImage else { return nil }
        return (ratio, UIImage(cgImage: cgImage))
    }
    #endif
}
