#if os(iOS) || os(macOS)
import Combine
import AVFoundation
import Foundation
import OSLog
#if os(iOS)
import UIKit
#endif

@MainActor
final class PlayerService: ObservableObject {
    static let primary = PlayerService(second: false)
    private(set) static var secondary: PlayerService?
    static var selected: PlayerService?
    static var shared: PlayerService { selected ?? primary }
    static func secondPlayer() -> PlayerService {
        if let secondary { return secondary }
        let deck = PlayerService(second: true)
        secondary = deck
        return deck
    }

    let second: Bool
    private var preferencePrefix: String { second ? "player.secondary." : "player." }
    private var systemSession: NowPlayingManager? {
        NowPlayingManager.shared.controls(self) ? NowPlayingManager.shared : nil
    }
    private var resumeFlag: Bool {
        get { second ? UserDefaults.standard.bool(forKey: "player.secondary.wasPlaying") : SettingsManager.shared.lastSessionWasPlaying }
        set {
            if second { UserDefaults.standard.set(newValue, forKey: "player.secondary.wasPlaying") }
            else { SettingsManager.shared.lastSessionWasPlaying = newValue }
        }
    }

    // A simultaneous restart waits for both decoders, including restored queues.
    private(set) var awaitingPair = false
    var pairReady: Bool {
        if let flacPlayer { return flacPlayer.isReadyForPlayback }
        return engine.currentItem?.status == .readyToPlay && !pairSeeking
    }
    private var pairSeeking = false
    func preparePair() {
        guard !isPlaying, let currentTrack else { return }
        awaitingPair = true
        if flacPlayer == nil && engine.currentItem == nil {
            startPlaying(currentTrack, resumeAt: progress)
        } else {
            isPlaying = true
        }
    }
    func releasePair() {
        guard awaitingPair else { return }
        awaitingPair = false
        guard isPlaying else { return }
        #if os(iOS)
        matchCurrentUSBRate()
        #endif
        if let flacPlayer { flacPlayer.play() }
        else if engine.currentItem != nil && !pairSeeking { engine.play() }
        scrobbleStartIfNeeded()
        systemSession?.updateElapsed(progress, rate: 1)
    }

    // MARK: - Observable state

    // 来源属于整条队列，插播、下一首、移除和重排均不改写。
    @Published private(set) var playlistOrigin: QueuePlaylistOrigin?
    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            DurationReporter.shared.onTrackChanged(currentTrack, sourceID: source.sourceID, isPlaying: isPlaying)
        }
    }

    /// 这一首当前正在播的那条流：URL、实际档位、命中平台。
    /// 下载档位与它同一档位时直接复用同一份字节（见 `MusicAPI.playbackSharedDownloadResource`），
    /// 保证「播放拿到什么档位，下载就是同一份文件」——播放接口和下载接口对同一档位
    /// 可能给出不同转码（网易云母带能播、下载接口只给无损），复用播放这条流才一致。
    struct PlaybackStream: Sendable {
        let trackID: Int
        let url: URL
        let quality: String?
        let platform: MusicPlatform?
        var localFileURL: URL? = nil
        var headers: [String: String] = [:]
        var format: OfflineAudioFormat? = nil
        var isCustomSource: Bool = false
    }
    private(set) var playbackStream: PlaybackStream? {
        didSet {
            #if os(iOS)
            DLNACastService.shared.onPlaybackStreamChanged(playbackStream, track: currentTrack, isPlaying: isPlaying, position: progress)
            #endif
        }
    }

    /// 只有正在播的这一首才算数；换了歌自然失效。
    func playbackStream(for trackID: Int) -> PlaybackStream? {
        guard let playbackStream, playbackStream.trackID == trackID else { return nil }
        return playbackStream
    }

    /// 播放直链过期导致下载失败时丢掉快照，重试走平台下载接口重新解析。
    func forgetPlaybackStream(trackID: Int) {
        guard playbackStream?.trackID == trackID else { return }
        playbackStream = nil
    }

    private var playbackAccountID: Int?
    @Published private(set) var source: PlaySource = .none
    @Published private(set) var isPlaying = false {
        didSet {
            DurationReporter.shared.onPlayingChanged(isPlaying, track: currentTrack, sourceID: source.sourceID, progress: progress)
            #if os(iOS)
            if isPlaying != oldValue {
                DLNACastService.shared.onPlayingChanged(isPlaying)
            }
            #endif
        }
    }
    @Published private(set) var isBuffering = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var servedQuality: String?
    /// 这一首是不是正在播本地已下载文件。
    @Published private(set) var playingOffline = false
    /// 这一首是不是借了别的已登录平台的音源；nil 表示走的是本平台官方（或本地）。
    @Published private(set) var borrowedPlatform: String?
    /// 自定义音源实际解析命中的平台代号（如 wy / tx / kg / kw）。
    @Published private(set) var customSourcePlatform: String?
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set {
            clock.progress = newValue
            DurationReporter.shared.onProgressUpdated(newValue)
        }
    }
    // 包含正在播放的一遍。0 表示未设限，有限次数只对当前歌曲生效。
    @Published private(set) var repeatPassesLeft = 0
    private var repeatsCurrentPass: Bool { repeatMode == .one && repeatPassesLeft != 1 }
    private var wrapsQueue: Bool { repeatMode == .all || repeatPassesLeft == 1 }
    private var savedRepeatMode: RepeatMode { repeatPassesLeft > 0 ? .all : repeatMode }
    @Published var repeatMode: RepeatMode = .all {
        didSet {
            if repeatMode != .one { repeatPassesLeft = 0 }
            UserDefaults.standard.set(savedRepeatMode.rawValue, forKey: preferencePrefix + "repeat")
        }
    }

    private func finishCountedRepeat() {
        if repeatPassesLeft > 0 { repeatMode = .all }
    }

    @Published private(set) var shuffleEnabled = false
    @Published var volume: Float = 1 {
        didSet {
            applyOutputVolume(volume)
            UserDefaults.standard.set(volume, forKey: preferencePrefix + "volume")
        }
    }

    @Published private(set) var isFMMode = false
    @Published private(set) var fmUpcoming: [Track] = []
    @Published private(set) var styleRadio: SimilarStyleRadio? {
        willSet { styleRadio?.loading?.cancel(); styleRadio?.retry?.cancel() }
    }
    var isStyleRadioMode: Bool { styleRadio != nil }
    private var isRadioSession: Bool { isFMMode || styleRadio != nil }
    private var fmRequestID: UUID?
    @Published private(set) var activeQishuiScene: QishuiListeningScene?
    private var qishuiFeedState: QishuiFeedState?
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet {
            if lyrics == nil {
                readingTask?.cancel()
                manualJyutpingTrack = nil
            }
        }
    }
    private var lyricRequestID = UUID()
    private var readingTask: Task<Void, Never>?
    private var manualJyutpingTrack: Int?
    @Published private var catalogueChorus: [ChorusSegment] = []
    var chorusSegments: [ChorusSegment] {
        catalogueChorus.isEmpty ? (lyrics?.estimatedChorus ?? []) : catalogueChorus
    }
    @Published private(set) var isLoadingLyrics = false
    @Published var activePanel: RightPanel?
    @Published var showNowPlaying = false

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var playbackList: [PlaybackQueuePlan.ListEntry] {
        PlaybackQueuePlan.fullList(queue: activeQueue, currentIndex: currentIndex, current: currentTrack, inserted: playNextList)
    }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }
    // Presentation only. A pending station must not expose the previous song to transport controls.
    @Published private(set) var stationPlaceholder: Track?
    var miniPlayerTrack: Track? {
        currentTrack ?? stationPlaceholder
    }

    /// 迷你条右滑预览的上一首（与 `previous()` 逻辑一致）。
    var previousPreviewTrack: Track? {
        if isRadioSession { return fmHistory.last }
        guard !activeQueue.isEmpty else { return nil }
        let idx = currentIndex - 1
        if idx >= 0, idx < activeQueue.count { return activeQueue[idx] }
        if repeatMode == .all { return activeQueue.last }
        return nil
    }

    /// 迷你条左滑预览的下一首（与 `advanceToNext()` 逻辑一致）。
    var nextPreviewTrack: Track? {
        if usesOfflineQueue { return nextCandidates(limit: 1).first?.track }
        if let inserted = playNextList.first { return inserted }
        if isRadioSession { return fmUpcoming.first }
        guard !activeQueue.isEmpty else { return nil }
        let idx = currentIndex + 1
        if idx < activeQueue.count { return activeQueue[idx] }
        if repeatMode == .all { return activeQueue.first }
        return nil
    }

    private func finishStationRequest() {
        fmRequestID = nil
        if stationPlaceholder != nil { stationPlaceholder = nil }
    }

    // MARK: - Engine

    private var engine = AVPlayer()

    private func attachPlaybackClock() {
        let observed = engine
        timeObserver = engine.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main
        ) { [weak self, weak observed] time in
            MainActor.assumeIsolated {
                guard let self, self.engine === observed, !self.isScrubbing else { return }
                // FLAC 分支有自己的时钟；AVPlayer 没有 currentItem 时 time 会停在旧值，
                // 两个时钟同时写 progress 就是「进度条在两首歌之间闪」。
                guard self.flacPlayer == nil else { return }
                // 切歌窗口里 engine 还挂在上一首上，这时候采时间会把进度条拽回去；暂停态不再推进进度。
                guard !self.isSwitchingTrack, self.isPlaying else { return }
                let rawSeconds = time.seconds
                guard rawSeconds.isFinite else { return }
                let seconds = self.duration > 0 ? min(max(0, rawSeconds), self.duration) : max(0, rawSeconds)

                // 歌词每个 tick 跟进；进度条按 0.45s 更新，锁屏由系统时钟推进。
                if seconds > 0, let station = self.styleRadio, !self.fmPlayingInsertion, let track = self.currentTrack {
                    station.didPlay(track)
                }
                self.updateLyricsCursor(at: seconds)
                if abs(seconds - self.progress) > 0.45 {
                    self.progress = seconds
                    self.systemSession?.sampleElapsed(seconds, rate: self.isPlaying ? 1 : 0)
                }
                // 末尾 20 秒预取下一首；最后 0.3 秒顺手做渐弱。
                if self.isPlaying, self.duration > 0 {
                    let remaining = self.duration - seconds
                    self.fadeOutIfNeeded(remaining: remaining)
                }
                if self.isPlaying, self.lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) {
                    self.persistState()
                }
            }
        }
    }
    #if os(iOS)
    private var incomingMix: MixDeck?
    private var mixPreparation: Task<Void, Never>?
    private var mixAutomation: Task<Void, Never>?
    private var promotedMix: MixDeck?
    private var mixAnalysisURL: URL?
    private var mixRetryAfter = Date.distantPast
    private var mixAnalyzer: AutoMixAudioAnalyzer?
    private var mixAnalyzerScope: String?
    #endif

    // MARK: - FLAC（帧精确）播放器
    // AVFoundation 解码 FLAC 时 seek 不落在精确帧上（同一文件按 t 跳转后解出的采样
    // 与基准完全对不上，mp3 则逐采样一致），所以无损 / Hi-Res / 母带这一支不用
    // AVPlayer：先落一个本地文件，再用 AVAudioEngine 按帧播放与定位。
    private var flacPlayer: FLACFilePlayer?

    private var flacTimer: DispatchSourceTimer?
    #if os(iOS)
    private var backgroundTransitionTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    private var lastPlaybackCheckpoint = ContinuousClock.now

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        if let flacPlayer { return flacPlayer.position }
        let t = engine.currentTime().seconds
        return t.isFinite ? t : progress
    }
    private var timeObserver: Any?
    private var itemObservations: Set<AnyCancellable> = []
    private var stallTask: Task<Void, Never>?
    /// 解析看门狗：切歌后迟迟不出声（无源曲解析链挂住/逐层试太久）时
    /// 判定失败并跳下一首，避免无限卡在这一首。stallTask 只管 item 装载后
    /// 的缓冲停滞，解析阶段此前没有任何超时收尾。
    private var resolveWatchdogTask: Task<Void, Never>?
    /// 已经真正出声的解析代次；看门狗只对未出声的代次开火。
    private var audibleGeneration: Int?
    private var audioResourceLoader: CachingAudioResourceLoader?

    // MARK: - 切歌过渡

    /// 切歌过渡中：界面据此显示一个紧凑的「加载中」，而不是整块重排。
    @Published private(set) var isSwitchingTrack = false
    private var fadeTask: Task<Void, Never>?
    private var isFadingOut = false

    /// DLNA 投送期间手机端静音续播（不修改用户保存的音量值，歌词与进度照常推进）。
    private(set) var isDLNAMuted = false

    func setDLNAMuted(_ muted: Bool) {
        isDLNAMuted = muted
        applyOutputVolume(volume)
    }

    /// 当前输出音量（用户音量 × 淡入淡出系数）。两套播放器各自设置。
    private func applyOutputVolume(_ value: Float) {
        let effective: Float = isDLNAMuted ? 0 : value
        engine.volume = effective
        flacPlayer?.setVolume(effective)
    }

    /// 新歌起播：从 0 淡到用户音量，避免「砰」地一声直接满音量。
    private func fadeIn(duration: TimeInterval = 0.32) {
        fadeTask?.cancel()
        isFadingOut = false
        let target = volume
        guard target > 0 else { return }
        let steps = max(1, Int(duration / 0.03))
        fadeTask = Task { [weak self] in
            for step in 1...steps {
                try? await Task.sleep(nanoseconds: 30_000_000)
                guard let self, !Task.isCancelled else { return }
                await MainActor.run {
                    self.applyOutputVolume(self.volume * Float(step) / Float(steps))
                }
                if Task.isCancelled { return }
            }
        }
    }

    /// 末尾渐弱：最后 0.3 秒把音量压到 0，和下一首的淡入接上；
    /// 若单曲循环或回拖进度离开末尾渐弱区间，则立刻恢复为用户音量。
    private func fadeOutIfNeeded(remaining: TimeInterval) {
        #if os(iOS)
        checkMix(remaining: remaining)
        if mixAutomation != nil { return }
        // 下一首已预加载就绪、曲终会无缝衔接时，不要再做末尾渐弱，
        // 否则接缝处会有一个明显的音量凹陷。
        if let deck = incomingMix, deck.ready, deck.isReadyNow, validMix(deck) { return }
        #endif
        if duration > 3, remaining > 0, remaining <= 0.3, isPlaying {
            isFadingOut = true
            let factor = Float(max(0, remaining / 0.3))
            applyOutputVolume(volume * factor)
        } else if isFadingOut, remaining > 0.3 {
            isFadingOut = false
            applyOutputVolume(volume)
        }
    }
    private var pendingAudioResourceLoader: CachingAudioResourceLoader?
    private var audioCacheLease: UUID?
    private var resolveGeneration = 0
    private var playbackIntent = UUID()

    @discardableResult
    func beginPlaybackIntent() -> UUID {
        playbackIntent = UUID()
        return playbackIntent
    }

    func isCurrentPlaybackIntent(_ intent: UUID) -> Bool { playbackIntent == intent }
    private var consecutiveFailures = 0
    /// Why the last playback URL request failed, when it failed in transit
    /// or the service refused it, rather than answering with no URL. Named
    /// in the 无法播放 toast, as on macOS (#209).
    private var lastResolveFailure: String?
    /// The code the service answered with when it gave no URL, named only
    /// when the song itself shows no reason it can't be played.
    private var lastRefusalCode: Int?
    private static let resolveLog = Logger(subsystem: "sb.moe.kumone", category: "playback")
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    private var scrobbled = false
    private var startScrobbled = false

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    private var offlineActivatedScope: String?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false

    private init(second: Bool) {
        self.second = second
        engine.actionAtItemEnd = .pause
        engine.allowsExternalPlayback = false
        sleepTimer.onDeadlineReached = { [weak self] in
            self?.pause()
        }
        volume = UserDefaults.standard.object(forKey: preferencePrefix + "volume") as? Float ?? 0.8
        engine.volume = volume
        let defaults = UserDefaults.standard
        // 移除顺序播放：旧 off 迁到列表循环；若恢复顺序模式，撤销此迁移并恢复旧值。
        if !defaults.bool(forKey: preferencePrefix + "repeat.threeModesMigrated") {
            if defaults.string(forKey: preferencePrefix + "repeat") == RepeatMode.off.rawValue {
                defaults.set(RepeatMode.all.rawValue, forKey: preferencePrefix + "repeat")
            }
            defaults.set(true, forKey: preferencePrefix + "repeat.threeModesMigrated")
        }
        repeatMode = defaults.string(forKey: preferencePrefix + "repeat") == RepeatMode.one.rawValue ? .one : .all

        #if os(iOS)
        ensureAudioSessionActive()

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // mediaserverd 重置后旧的 AVPlayer / AVAudioEngine 会静音空转，必须重建会话与引擎。
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleMediaServicesReset()
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
                if reason == .oldDeviceUnavailable && self.isPlaying { self.pause() }
                guard let port = Self.usbOutput else {
                    Self.restoreRateAfterUSBDisconnect()
                    return
                }
                // Setting a rate can trigger a configuration notification on the same DAC.
                guard self.isPlaying, !self.awaitingPair, reason != .oldDeviceUnavailable,
                      reason == .newDeviceAvailable || reason == .override ||
                        Self.lastUSBDevice != port.uid else { return }
                self.matchCurrentUSBRate()
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recoverStrandedTransitionIfNeeded()
            }
        }
        #endif

        attachPlaybackClock()

        if !second { NowPlayingManager.shared.attach(to: self) }


        offlineActivatedScope = AccountStore.shared.offlineScope
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
        }
        observePrefetchInputs()
        // The cache keeps its default limit until something writes to it, and
        // trims to that on every release; a cache-only session must not lose
        // songs on the way.
        if SettingsManager.shared.enableAudioCache {
            Task { try? await AudioCache.shared.enforce(maximumSizeMB: await SettingsManager.shared.effectiveAudioCacheSizeMB()) }
        }
        restoreState()
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false
    private var itemSampleRate: Double?
    private var rateProbe: Task<Void, Never>?
    // Both players share the hardware clock. During overlap the primary deck owns it.
    private static var previousPreference: Double?
    private static var lastUSBDevice: String?

    private static var usbOutput: AVAudioSessionPortDescription? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .usbAudio }
    }

    private static func restoreRateAfterUSBDisconnect() {
        lastUSBDevice = nil
        guard let previous = previousPreference else { return }
        previousPreference = nil
        do {
            try AVAudioSession.sharedInstance().setPreferredSampleRate(previous)
        } catch {
            resolveLog.warning("Could not restore pre-USB sample rate: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func matchUSBRate(_ rate: Double) {
        guard rate.isFinite, rate > 0, let port = Self.usbOutput,
              !second || !Self.primary.isPlaying else { return }
        let session = AVAudioSession.sharedInstance()
        Self.lastUSBDevice = port.uid
        guard session.sampleRate != rate || session.preferredSampleRate != rate else { return }
        if Self.previousPreference == nil { Self.previousPreference = session.preferredSampleRate }
        do {
            try session.setPreferredSampleRate(rate)
            let actual = session.sampleRate
            if actual != rate {
                Self.resolveLog.info("USB source \(rate, privacy: .public) Hz, session currently \(actual, privacy: .public) Hz")
            }
        } catch {
            Self.resolveLog.warning("USB sample rate \(rate, privacy: .public) Hz unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func matchCurrentUSBRate() {
        guard Self.usbOutput != nil else { return }
        if let flacPlayer {
            matchUSBRate(flacPlayer.sourceSampleRate)
        } else if let item = engine.currentItem {
            if let itemSampleRate {
                matchUSBRate(itemSampleRate)
                return
            }
            // The initial track lookup may have timed out, or USB was connected mid-song.
            rateProbe?.cancel()
            rateProbe = Task { @MainActor [weak self, weak item] in
                guard let asset = item?.asset,
                      let audio = try? await asset.loadTracks(withMediaType: .audio).first,
                      let rate = await Self.sourceRate(audio), !Task.isCancelled,
                      let self, let item, self.engine.currentItem === item else { return }
                self.itemSampleRate = rate
                if self.isPlaying && !self.awaitingPair { self.matchUSBRate(rate) }
            }
        }
    }

    private static func sourceRate(_ track: AVAssetTrack) async -> Double? {
        guard let descriptions = try? await track.load(.formatDescriptions) else { return nil }
        for description in descriptions {
            if let rate = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mSampleRate,
               rate.isFinite, rate > 0 { return rate }
        }
        return nil
    }

    private func bindPlayingFormat(_ player: FLACFilePlayer) {
        player.onPlayingFormat = { [weak self] rate in self?.matchUSBRate(rate) }
    }

    /// 每次起播/恢复前重新确认 `.playback` 类别与激活态，避免冷启动失败或系统/WebView 覆盖类别后
    /// 在静音键开启状态下出现「进度条走但无声、切歌也无声、重开才好」的现象。
    private func ensureAudioSessionActive() {
        let session = AVAudioSession.sharedInstance()
        let desiredOptions: AVAudioSession.CategoryOptions = SettingsManager.shared.allowConcurrentPlayback ? [.mixWithOthers] : []
        if !second,
           session.category != .playback || session.mode != .default || session.categoryOptions != desiredOptions {
            do {
                try session.setCategory(.playback, mode: .default, options: desiredOptions)
            } catch {
                Self.resolveLog.warning("Failed to set audio session category: \(error.localizedDescription, privacy: .public)")
            }
        }
        do {
            try session.setActive(true)
        } catch {
            Self.resolveLog.warning("Failed to activate audio session: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func handleMediaServicesReset() {
        Self.lastUSBDevice = nil
        Self.previousPreference = nil
        let wasPlaying = isPlaying
        let resumePosition = livePlaybackTime
        cancelMix()
        stopObservingItem()
        stopFLAC()
        if let timeObserver {
            engine.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        engine = AVPlayer()
        engine.actionAtItemEnd = .pause
        engine.allowsExternalPlayback = false
        engine.isMuted = false
        engine.volume = isDLNAMuted ? 0 : volume
        attachPlaybackClock()
        ensureAudioSessionActive()
        if wasPlaying, let track = currentTrack {
            startPlaying(track, resumeAt: resumePosition)
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            cancelMix()
            cancelStallCheck()
            cancelResolveWatchdog()
            endBackgroundTransitionTask()
            engine.pause()
            flacPlayer?.pause()
            if isPlaying {
                // The system already silenced us; sync our state and UI.
                isPlaying = false
                self.systemSession?.updateElapsed(progress, rate: 0)
                persistState()
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            guard shouldResume else { return }
            #if os(iOS)
            ensureAudioSessionActive()
            #endif
            if engine.currentItem == nil, flacPlayer == nil, let track = currentTrack {
                startPlaying(track, resumeAt: progress)
                return
            }
            isPlaying = true
            matchCurrentUSBRate()
            engine.isMuted = false
            if !isFadingOut { applyOutputVolume(volume) }
            if let flacPlayer {
                flacPlayer.play()
            } else {
                engine.play()
            }
            if let track = currentTrack { armResolveWatchdog(track: track, generation: resolveGeneration) }
            self.systemSession?.updateElapsed(progress, rate: 1)
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    var startsWithCurrentOfficial = false

    func play(tracks: [Track], source: PlaySource, origin: QueuePlaylistOrigin? = nil, startAt track: Track? = nil,
              context: PlayContext? = nil, preferCurrentOfficial: Bool? = nil) {
        #if os(iOS)
        if let target = DualPlayback.explicitTarget, target !== self {
            target.play(tracks: tracks, source: source, origin: origin, startAt: track, context: context, preferCurrentOfficial: preferCurrentOfficial)
            return
        }
        #endif
        let preferred = preferCurrentOfficial ?? startsWithCurrentOfficial
        let tracks = tracks.map { $0.preferringActiveOfficial(preferred) }
        beginPlaybackIntent()
        guard !tracks.isEmpty else { return }
        tracks.forEach { ExtraPlatformRouter.shared.restore($0) }
        if let context { recordRecent(context) }
        isFMMode = false
        styleRadio = nil
        finishStationRequest()
        activeQishuiScene = nil
        qishuiFeedState = nil
        if !fmUpcoming.isEmpty { fmUpcoming = [] }
        if !fmHistory.isEmpty { fmHistory = [] }
        finishCountedRepeat()
        playlistOrigin = origin
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        startPlaying(activeQueue[currentIndex])
    }

    func playShuffled(tracks: [Track], source: PlaySource, origin: QueuePlaylistOrigin? = nil, context: PlayContext? = nil) {
        if shuffleEnabled && !isRadioSession {
            applyPlaybackMode(.loopAll)
            return
        }
        guard let first = tracks.randomElement() else { return }
        // toggleShuffle() deliberately ignores radio mode; starting a collection leaves it.
        repeatMode = .all
        shuffleEnabled = true
        play(tracks: tracks, source: source, origin: origin, startAt: first, context: context)
    }

    func playTrack(_ track: Track) {
        beginPlaybackIntent()
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(activeQueue[idx])
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track.preferringActiveOfficial(startsWithCurrentOfficial))
        if playNow || currentTrack == nil {
            finishCountedRepeat()
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放", bundle: AppLanguage.bundle))
        }
    }

    func togglePlayPause() {
        beginPlaybackIntent()
        guard let track = currentTrack else { return }
        if isPlaying {
            pause()
            return
        } else if let flacPlayer, flacPlayer.isLoaded {
            #if os(iOS)
            ensureAudioSessionActive()
            matchCurrentUSBRate()
            #endif
            if !isFadingOut { applyOutputVolume(volume) }
            flacPlayer.play()
            isPlaying = true
            armResolveWatchdog(track: track, generation: resolveGeneration)
            scrobbleStartIfNeeded()
        } else if engine.currentItem == nil || engine.currentItem?.status == .failed {
            // Restored session or stale/failed background item (e.g. CarPlay reconnect): re-resolve the source.
            startPlaying(track, resumeAt: progress)
            return
        } else {
            #if os(iOS)
            ensureAudioSessionActive()
            matchCurrentUSBRate()
            #endif
            engine.isMuted = false
            if !isFadingOut { applyOutputVolume(volume) }
            engine.play()
            isPlaying = true
            armResolveWatchdog(track: track, generation: resolveGeneration)
            scrobbleStartIfNeeded()
        }
        self.systemSession?.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }

    func pause() {
        pausePlayback(keepingStationDisplay: false)
    }

    private func pausePlayback(keepingStationDisplay: Bool) {
        awaitingPair = false
        cancelMix()
        beginPlaybackIntent()
        styleRadio?.retry?.cancel()
        if keepingStationDisplay { fmRequestID = nil } else { finishStationRequest() }
        cancelStallCheck()
        cancelResolveWatchdog()
        #if os(iOS)
        wasPlayingBeforeInterruption = false
        #endif
        engine.pause()
        flacPlayer?.pause()
        isPlaying = false
        endBackgroundTransitionTask()
        AudioSpectrum.shared.reset()
        self.systemSession?.updateElapsed(progress, rate: 0)
        persistState()
    }

    func next() {
        beginPlaybackIntent()
        finishCountedRepeat()
        advanceToNext(userInitiated: true)
    }

    func previous() {
        finishCountedRepeat()
        beginPlaybackIntent()
        if isRadioSession {
            guard !fmHistory.isEmpty else {
                seek(to: 0)
                return
            }
            let prev = fmHistory.removeLast()
            if let current = currentTrack, current.id != prev.id {
                fmUpcoming.insert(current, at: 0)
            }
            fmPlayingInsertion = false
            pendingAutoAdvance = true
            startPlaying(prev)
            return
        }
        // 「上一首」就是切到上一首：不再因为已经播了几秒就先回到本曲开头。
        if activeQueue.isEmpty {
            seek(to: 0)
            return
        }
        var idx = currentIndex - 1
        if idx < 0 {
            guard repeatMode == .all else {
                seek(to: 0)
                return
            }
            idx = activeQueue.count - 1
        }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// The lead makes a line light up just before it is sung (与 macOS 一致）：
    /// 采样 tick 本身 0.2s 一次，不带提前量换行平均晚 0.1s、最多晚 0.2s，
    /// 再叠滚动动画，听感就是歌词慢半拍。
    private func updateLyricsCursor(at seconds: TimeInterval) {
        let index = lyrics?.activeIndex(at: seconds + 0.2)
        if index != lyricsCursor.activeIndex {
            lyricsCursor.activeIndex = index
        }
        #if os(iOS)
        systemSession?.advanceCarLyrics(at: seconds)
        #endif
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        lyricsCursor.seekRevision &+= 1
        #if os(iOS)
        DLNACastService.shared.onSeeked(to: seconds)
        #endif
        cancelMix()
        if duration <= 0 || duration - seconds > 0.3 {
            fadeTask?.cancel()
            isFadingOut = false
            applyOutputVolume(volume)
        }
        #if os(iOS)
        // Use the requested position, not the old player clock during an asynchronous seek.
        mixRetryAfter = .distantPast
        defer { checkMix(remaining: duration - seconds, preparingOnly: true) }
        #endif
        if let flacPlayer {
            flacPlayer.seek(to: seconds)
            progress = seconds
            updateLyricsCursor(at: seconds)
            self.systemSession?.updateElapsed(seconds, rate: isPlaying ? 1 : 0)
            persistState()
            if let completion {
                Task { @MainActor in completion() }
            }
            return
        }
        progress = seconds
        updateLyricsCursor(at: seconds)
        engine.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                if let self, !self.isFadingOut, self.duration <= 0 || self.duration - seconds > 0.3 {
                    self.applyOutputVolume(self.volume)
                }
                completion?()
            }
        }
        self.systemSession?.updateElapsed(seconds, rate: isPlaying ? 1 : 0)
        persistState()
    }

    func toggleShuffle() {
        guard !isRadioSession else { return }
        repeatMode = .all
        shuffleEnabled.toggle()
        guard let current = currentTrack else { return }
        if shuffleEnabled {
            reshuffle(keeping: current)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
    }

    func cycleRepeatMode() {
        applyPlaybackMode(repeatMode == .one || shuffleEnabled ? .loopAll : .loopOne)
    }

    func cyclePlaybackMode() {
        applyPlaybackMode(shuffleEnabled ? .loopAll : (repeatMode == .one ? .shuffle : .loopOne))
    }

    enum PlaybackMode { case shuffle, loopAll, loopOne }

    func applyPlaybackMode(_ mode: PlaybackMode, passes: Int = 0) {
        guard !isRadioSession else { return }
        if shuffleEnabled != (mode == .shuffle) { toggleShuffle() }
        cancelMix()
        repeatPassesLeft = mode == .loopOne ? max(0, passes) : 0
        repeatMode = mode == .loopOne ? .one : .all
        persistState()
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            jumpToUpcoming(at: nextIdx, matching: track.id)
            return
        }
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            return
        }
        if let idx = queue.firstIndex(where: { $0.id == track.id }), idx != currentIndex || shuffleEnabled {
            queue.remove(at: idx)
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.id == track.id }) {
            shuffledQueue.remove(at: idx)
        }
    }

    func jumpToPlaylistEntry(_ entry: PlaybackQueuePlan.ListEntry) {
        guard !entry.isCurrent else { return }
        switch entry.id {
        case .detachedCurrent: return
        case .inserted(let index):
            jumpToUpcoming(at: index, matching: entry.track.id)
        case .queue(let index):
            let queue = activeQueue
            guard queue.indices.contains(index), queue[index].id == entry.track.id else { return }
            beginPlaybackIntent()
            if index > currentIndex { playNextList.removeAll() }
            currentIndex = index
            startPlaying(queue[index])
        }
    }

    func removePlaylistEntry(_ entry: PlaybackQueuePlan.ListEntry) {
        guard !entry.isCurrent else { return }
        switch entry.id {
        case .detachedCurrent:
            return
        case .inserted(let index):
            guard playNextList.indices.contains(index), playNextList[index].id == entry.track.id else { return }
            playNextList.remove(at: index)
        case .queue(let index):
            let active = activeQueue
            guard active.indices.contains(index), active[index].id == entry.track.id,
                  index != currentIndex || currentTrack?.id != entry.track.id else { return }
            removeQueueRow(at: index, trackID: entry.track.id)
            if index <= currentIndex { currentIndex -= 1 }
        }
        persistState()
    }

    /// 批量移除播放列表里选中的行。当前曲永远保留；同名重复曲按行
    /// （ListEntry.id 的出现位置）删，不误删另一首。FM 模式队列由电台
    /// 控制，不允许批量删。
    func removePlaylistEntries(_ entries: [PlaybackQueuePlan.ListEntry]) {
        guard !isFMMode else { return }
        // 倒序删除：先删靠后的行，靠前行的下标在轮到它时还没被挪动。
        let queueRows = entries.compactMap { entry -> (index: Int, trackID: Int)? in
            guard !entry.isCurrent, case .queue(let index) = entry.id else { return nil }
            return (index, entry.track.id)
        }.sorted { $0.index > $1.index }
        let insertedRows = entries.compactMap { entry -> (index: Int, trackID: Int)? in
            guard !entry.isCurrent, case .inserted(let index) = entry.id else { return nil }
            return (index, entry.track.id)
        }.sorted { $0.index > $1.index }
        guard !queueRows.isEmpty || !insertedRows.isEmpty else { return }
        for row in insertedRows {
            guard playNextList.indices.contains(row.index),
                  playNextList[row.index].id == row.trackID else { continue }
            playNextList.remove(at: row.index)
        }
        for row in queueRows {
            let active = activeQueue
            guard active.indices.contains(row.index), active[row.index].id == row.trackID,
                  row.index != currentIndex || currentTrack?.id != row.trackID else { continue }
            removeQueueRow(at: row.index, trackID: row.trackID)
            if row.index <= currentIndex { currentIndex -= 1 }
        }
        persistState()
    }

    /// 清空播放列表，只保留正在播的这一首继续播。FM 模式队列由电台
    /// 控制，不允许清空。
    func clearPlaylistKeepingCurrent() {
        guard !isFMMode else { return }
        playNextList.removeAll()
        let active = activeQueue
        if let currentTrack, active.indices.contains(currentIndex),
           active[currentIndex].id == currentTrack.id {
            // 队列里只留当前这一行（重复曲也只留正在播的这次出现），
            // 两个顺序保持一致，随机开关之后切回去还是这一首。
            let keep = active[currentIndex]
            queue = [keep]
            shuffledQueue = shuffleEnabled ? [keep] : []
            currentIndex = 0
        } else {
            // 当前曲不在队列里（游离当前曲）或根本没有当前曲：
            // 队列全清，正在播的照常播完。
            queue = []
            shuffledQueue = []
            currentIndex = -1
        }
        persistState()
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset):
            if isRadioSession {
                beginPlaybackIntent()
                finishStationRequest()
                fmPlayingInsertion = true
            }
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    private var fmPrefersCurrentOfficial = false
    private var fmPlayingInsertion = false
    private var radioPlatform: MusicPlatform?
    private var fmRecent: [Int] = []
    private var fmHistory: [Track] = []
    private var fmRejected: Set<Int> = []
    private var qishuiPlayed: [QishuiPlayedMedia] = []

    func startFM(preferCurrentOfficial: Bool? = nil, platform: MusicPlatform? = nil,
                 scene: QishuiListeningScene? = nil) {
        let target = platform ?? AccountStore.shared.activePlatform
        let scene = target == .qishui ? (scene ?? .defaultRecommendation) : nil
        if isFMMode, radioPlatform == target, activeQishuiScene == scene, isPlaying || fmRequestID != nil { return }
        beginPlaybackIntent()
        pausePlayback(keepingStationDisplay: scene != nil)
        resolveGeneration += 1
        engine.replaceCurrentItem(with: nil)
        stopFLAC()
        releaseCurrentPlaybackResources()
        // Rapid mode changes keep the last displayed track until the winning request completes.
        if scene != nil, let currentTrack { stationPlaceholder = currentTrack }
        currentTrack = nil
        consecutiveFailures = 0
        styleRadio = nil
        recordRecent(scene.map { PlayContext(kind: .fm, id: 0, name: $0.title) } ?? .fm)
        radioPlatform = target
        #if os(iOS)
        // The station chooses the list; resolve its audio like ordinary recommendations.
        fmPrefersCurrentOfficial = preferCurrentOfficial ?? true
        #else
        fmPrefersCurrentOfficial = target == AccountStore.shared.activePlatform && (preferCurrentOfficial ?? startsWithCurrentOfficial)
        #endif
        activeQishuiScene = scene
        qishuiFeedState = nil
        qishuiPlayed = []
        fmRecent = []
        fmHistory = []
        fmRejected = []
        fmUpcoming = []
        fmPlayingInsertion = false
        isFMMode = true
        isBuffering = true
        shuffleEnabled = false
        repeatMode = .all
        finishCountedRepeat()
        playlistOrigin = nil
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    /// 独立的「相似风格漫游」入口：与私人漫游（`isFMMode` / `FMView`）严格隔离，不占用或改写私人漫游状态。
    func startSimilarStyleRadio(seed: Track) {
        _ = beginPlaybackIntent()
        pausePlayback(keepingStationDisplay: false)
        resolveGeneration += 1
        engine.replaceCurrentItem(with: nil)
        stopFLAC()
        releaseCurrentPlaybackResources()
        currentTrack = nil
        consecutiveFailures = 0
        isFMMode = false
        styleRadio = SimilarStyleRadio(seed: seed)
        radioPlatform = .netease
        #if os(iOS)
        fmPrefersCurrentOfficial = true
        #else
        fmPrefersCurrentOfficial = false
        #endif
        activeQishuiScene = nil
        qishuiFeedState = nil
        qishuiPlayed = []
        fmRecent = []
        fmHistory = []
        fmRejected = []
        fmUpcoming = []
        fmPlayingInsertion = false
        isBuffering = false
        shuffleEnabled = false
        repeatMode = .all
        finishCountedRepeat()
        playlistOrigin = nil
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        selectedCustomStream = nil
        pendingCachedStream = nil
        startPlaying(seed.preferringActiveOfficial(false))
        ToastCenter.shared.show("相似风格漫游 · " + seed.name)
    }

    func fmNext() {
        beginPlaybackIntent()
        guard isRadioSession else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        beginPlaybackIntent()
        guard isFMMode, let track = currentTrack else { return }
        if fmPlayingInsertion { fmNext(); return }
        if fmRejected.count >= 256 { fmRejected.removeAll() }
        fmRejected.insert(track.id)
        fmUpcoming.removeAll { $0.id == track.id }
        let scope = offlineAccountScope
        let netease = (radioPlatform ?? AccountStore.shared.activePlatform) == .netease && AccountStore.shared.hasAuthCookie
        Task {
            await fmAdvance()
            if netease, scope == offlineAccountScope { try? await MusicAPI.fmTrash(id: track.id) }
        }
    }

    private func retryStyleAdvance(_ station: SimilarStyleRadio) {
        station.retry?.cancel()
        let intent = playbackIntent
        let generation = resolveGeneration
        let scope = offlineAccountScope
        let delay = station.retryDelay
        station.retryDelay = min(60, delay * 2)
        if delay == 5 { ToastCenter.shared.show("正在重新寻找可播放的相似歌曲") }
        station.retry = Task { @MainActor [weak self, weak station] in
            do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
            catch { return }
            guard let self, let station, self.styleRadio === station,
                  self.isCurrentPlaybackIntent(intent), self.resolveGeneration == generation,
                  self.offlineAccountScope == scope, !self.usesOfflineQueue else { return }
            station.retry = nil
            self.consecutiveFailures = 0
            await self.fmAdvance()
        }
    }

    private func prepareStyleBatch(continuing: Bool = false) {
        guard let station = styleRadio, station.loading == nil,
              fmUpcoming.count < (continuing ? 30 : 10), !usesOfflineQueue else { return }
        let scope = offlineAccountScope
        station.loading = Task { @MainActor [weak self] in
            var added = false
            defer {
                station.loading = nil
                if added, let self, self.styleRadio === station, !Task.isCancelled {
                    self.prepareStyleBatch(continuing: true)
                }
            }
            do {
                let batch = try await station.nextBatch(pending: self?.fmUpcoming.count ?? 0)
                #if os(iOS)
                await station.refineLocal(batch, scope: scope)
                #endif
                guard let self, self.styleRadio === station, self.offlineAccountScope == scope,
                      !Task.isCancelled else { return }
                let previous = self.fmUpcoming.count
                self.fmUpcoming += batch.filter {
                    $0.id != self.currentTrack?.id && !self.fmRejected.contains($0.id) && station.eligible($0)
                }
                added = self.fmUpcoming.count > previous
            } catch {
                // The pending advance can still use a previously played track.
                return
            }
        }
    }

    private func fetchNextFMTracks(for request: UUID, platform: MusicPlatform) async -> [Track] {
        if let scene = activeQishuiScene {
            let state = qishuiFeedState ?? QishuiMusicAPI.shared.feedState(.scene(scene))
            let played = DurationReporter.shared.isEnabled(for: .qishui) ? qishuiPlayed : []
            do {
                let page = try await ProviderPlatformOverride.runHome(as: .qishui) {
                    try await QishuiMusicAPI.shared.feedPage(state, played: played)
                }
                guard fmRequestID == request else { return [] }
                qishuiFeedState = page.state.hasMore && !page.songs.isEmpty ? page.state : nil
                return ExtraPlatformRouter.shared.tracks(page.songs)
            } catch {
                if fmRequestID == request { qishuiFeedState = nil }
                return []
            }
        }
        return (try? await RecommendationSongLists.load(platform, roaming: true).tracks) ?? []
    }

    private func refillPersonalRadio(request: UUID, isCurrent: () -> Bool) async {
        var fallback: [Track] = []
        for attempt in 0..<3 {
            guard isCurrent() else { return }
            let tracks = await fetchNextFMTracks(for: request, platform: radioPlatform ?? AccountStore.shared.activePlatform)
            guard isCurrent() else { return }
            var seen = Set<Int>()
            let available = tracks.filter { $0.id != currentTrack?.id && !fmRejected.contains($0.id) && seen.insert($0.id).inserted }
                .map { $0.preferringActiveOfficial(fmPrefersCurrentOfficial) }
            if !available.isEmpty { fallback = available }
            let fresh = available.filter { !fmRecent.contains($0.id) }
            if !fresh.isEmpty {
                fmUpcoming = Array(fresh.prefix(30))
                break
            }
            // A finite or stale Qishui feed must begin a new session, not end playback.
            if activeQishuiScene != nil { qishuiFeedState = nil }
            if attempt < 2, available.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            if !available.isEmpty, activeQishuiScene == nil { break }
        }
        if fmUpcoming.isEmpty { fmUpcoming = Array(fallback.prefix(30)) }
    }

    private func fmAdvance() async {
        guard isRadioSession, fmRequestID == nil else { return }
        styleRadio?.retry?.cancel()
        styleRadio?.retry = nil
        if usesOfflineQueue {
            if stationPlaceholder != nil { stationPlaceholder = nil }
            isBuffering = false
            advanceOffline()
            return
        }
        let request = UUID()
        fmRequestID = request
        let scope = offlineAccountScope
        let generation = resolveGeneration
        defer { if fmRequestID == request { finishStationRequest() } }

        func isCurrent() -> Bool {
            fmRequestID == request && isRadioSession && scope == offlineAccountScope
                && generation == resolveGeneration && !Task.isCancelled
        }
        if DurationReporter.shared.isEnabled(for: .qishui), !fmPlayingInsertion, activeQishuiScene != nil, let played = QishuiPlayedMedia(track: currentTrack, position: progress) {
            qishuiPlayed.append(played)
            if qishuiPlayed.count > 24 { qishuiPlayed.removeFirst() }
        }
        if let station = styleRadio {
            fmUpcoming.removeAll { !station.eligible($0) }
        }
        if playNextList.isEmpty && fmUpcoming.isEmpty {
            isBuffering = true
            beginBackgroundTransitionTask()
            if let station = styleRadio {
                var excluded = fmRejected
                if let id = currentTrack?.id { excluded.insert(id) }
                if let replay = station.replay(excluding: excluded) {
                    // startPlaying will refill asynchronously while the reserve plays.
                    fmUpcoming.append(replay)
                } else {
                    prepareStyleBatch()
                    await station.loading?.value
                    guard isCurrent(), styleRadio === station else { return }
                }
            } else {
                await refillPersonalRadio(request: request, isCurrent: isCurrent)
            }
        }
        guard isCurrent() else { return }
        // 等待电台补歌时也可能有新的插队请求。
        if !playNextList.isEmpty {
            fmPlayingInsertion = true
            pendingAutoAdvance = true
            startPlaying(playNextList.removeFirst())
            return
        }
        guard !fmUpcoming.isEmpty else {
            isBuffering = false
            endBackgroundTransitionTask()
            if engine.currentItem == nil || progress >= duration { isPlaying = false }
            if let station = styleRadio { retryStyleAdvance(station) }
            else { ToastCenter.shared.show(String(localized: "暂未取得下一首，请点击下一首重试", bundle: AppLanguage.bundle)) }
            return
        }
        fmPlayingInsertion = false
        if let current = currentTrack, fmHistory.last?.id != current.id {
            fmHistory.append(current)
            if fmHistory.count > 50 { fmHistory.removeFirst(fmHistory.count - 50) }
        }
        let track = fmUpcoming.removeFirst()
        fmRecent.append(track.id)
        if fmRecent.count > 64 { fmRecent.removeFirst(fmRecent.count - 64) }
        pendingAutoAdvance = true
        startPlaying(track)
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool) {
        #if os(iOS)
        // 手动切歌也用已预加载好的下一首：立即起播，不再从头解析造成空隙。
        // 只接「正好是下一首」的预加载（skipped 是跳过无源曲后的下下首，手动切不能跳歌）。
        if userInitiated, isPlaying, !isScrubbing, let deck = incomingMix,
           deck.skipped == nil, deck.ready, deck.isReadyNow, validMix(deck),
           promoteMix(deck) {
            return
        }
        #endif
        if usesOfflineQueue, !nextCandidates().isEmpty {
            pendingAutoAdvance = !userInitiated
            advanceOffline()
            return
        }
        if isRadioSession {
            let intent = playbackIntent
            beginBackgroundTransitionTask()
            Task {
                guard isCurrentPlaybackIntent(intent), isRadioSession else { return }
                await fmAdvance()
            }
            return
        }
        if !playNextList.isEmpty {
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track)
            return
        }
        guard !activeQueue.isEmpty else { return }
        var idx = currentIndex + 1
        if idx >= activeQueue.count {
            guard repeatMode == .all else {
                if userInitiated {
                    ToastCenter.shared.show(String(localized: "已经是最后一首了", bundle: AppLanguage.bundle))
                } else {
                    isPlaying = false
                    self.systemSession?.updateElapsed(progress, rate: 0)
                }
                return
            }
            idx = 0
        }
        currentIndex = idx
        pendingAutoAdvance = !userInitiated
        startPlaying(activeQueue[idx])
    }

    private func handleItemEnded() {
        #if os(iOS)
        if let deck = incomingMix, promoteMix(deck) { return }
        cancelMix()
        #endif
        cancelStallCheck()
        scrobbleIfNeeded(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            return
        }

        guard isPlaying else { return }

        if repeatsCurrentPass, !isRadioSession {
            if repeatPassesLeft > 1 { repeatPassesLeft -= 1 }
            scrobbled = false
            isPlaying = true
            fadeTask?.cancel()
            isFadingOut = false
            applyOutputVolume(volume)
            seek(to: 0)
            if let flacPlayer {
                flacPlayer.play()
            } else {
                engine.play()
            }
            return
        }
        finishCountedRepeat()
        advanceToNext(userInitiated: false)
    }

    // MARK: - Source resolution

    /// 播放中改音质：按当前位置重新解析并装载，队列/歌词/进度都不丢。
    private var selectedCustomStream: (trackID: Int, quality: AudioQuality, stream: CustomSourceResolver.ResolvedStream)?
    private var customPlaybackFile: CustomSourceAudioFiles.Clip?
    /// 自定义音源命中的流：先流播出声；真失败过一次再退回整曲下载。
    private var directCustomStream: CustomSourceResolver.ResolvedStream?
    private var forceCustomDownloadOnce = false

    /// 命中即播的闸门：只放行第一个达标候选；扫描继续跑完，但后续结果只写回缓存，不再切播。
    @MainActor private final class CustomHitGate {
        var started = false
        var task: Task<Void, Never>?
    }

    func switchToCustomSource(_ candidate: CustomSourceResolver.MenuOption) {
        guard let track = currentTrack, !playingOffline else { return }
        let generation = resolveGeneration
        Task {
            guard let stream = await CustomSourceResolver.resolve(track: track, candidate: candidate) else {
                ToastCenter.shared.show("音源不可用，请重新查询")
                return
            }
            guard generation == resolveGeneration, currentTrack == track else { return }
            let tier = CustomSourceResolver.queryTier(for: candidate.token) ?? AudioQuality(rawValue: stream.quality) ?? .exhigh
            selectedCustomStream = (track.id, tier, stream)
            bypassLocalOnce = true
            startPlaying(track, resumeAt: progress)
        }
    }

    func reloadCurrentTrackForQualityChange(quality: AudioQuality? = nil) {
        guard let track = currentTrack else { return }
        // 手动换档不使用旧的流式缓存；已下载的整曲仍优先。
        bypassLocalOnce = true
        startPlaying(track, resumeAt: progress, quality: quality)
    }

    func reloadCurrentTrackForSourceChange() {
        guard let track = currentTrack else { return }
        bypassLocalOnce = !PlaybackSources.shared.mode.isAutomatic
        let resumePosition = max(progress, livePlaybackTime)
        startPlaying(track, resumeAt: resumePosition)
    }

    private func trackSourcePlatform(_ track: Track) -> ProviderSongSource {
        if let src = track.platformSong?.source { return src }
        if QQMusicAuth.shared.trackMeta(for: track.id) != nil { return .qq }
        return .netease
    }

    /// 下一次解析跳过旧的流式缓存（不影响已下载文件）。
    private var bypassLocalOnce = false
    private var attemptedPlaybackSources: Set<String> = []
    private var playingAlternateSource = false

    #if os(iOS)
    /// 锁屏长时切歌若在极少数情况下被系统强行挂起在切歌空窗，回到前台时自动补拉一次当前曲目。
    private func recoverStrandedTransitionIfNeeded() {
        guard isPlaying, let track = currentTrack else { return }
        let hasActiveOutput = (engine.currentItem != nil && engine.timeControlStatus != .paused) || flacPlayer != nil
        guard isSwitchingTrack || !hasActiveOutput else { return }
        ensureAudioSessionActive()
        matchCurrentUSBRate()
        if engine.currentItem != nil && engine.timeControlStatus == .paused {
            engine.isMuted = false
            if !isFadingOut { applyOutputVolume(volume) }
            engine.play()
        } else if engine.currentItem == nil && flacPlayer == nil {
            startPlaying(track, resumeAt: progress)
        }
    }

    private func beginBackgroundTransitionTask() {
        // 每次新切歌都向系统续领一个干净的后台过渡租约，再释放旧租约，避免跨曲沿用快到期的旧租约。
        let previous = backgroundTransitionTask
        let next = UIApplication.shared.beginBackgroundTask(withName: "com.antunes.track-transition") { [weak self] in
            self?.endBackgroundTransitionTask()
        }
        backgroundTransitionTask = next
        if previous != .invalid && previous != next {
            UIApplication.shared.endBackgroundTask(previous)
        }
    }

    private func endBackgroundTransitionTask() {
        guard backgroundTransitionTask != .invalid else { return }
        let task = backgroundTransitionTask
        backgroundTransitionTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    #else
    private func beginBackgroundTransitionTask() {}
    private func endBackgroundTransitionTask() {}
    #endif

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0, quality: AudioQuality? = nil) {
        cancelMix()
        #if os(iOS)
        let isPromotedMix = promotedMix != nil
        mixAnalysisURL = nil
        mixRetryAfter = .distantPast
        #else
        let isPromotedMix = false
        #endif
        if isPromotedMix || currentTrack?.id != track.id { finishCountedRepeat() }
        ExtraPlatformRouter.shared.restore(track)
        prepareStyleBatch()
        cachedStreamInUse = false
        // 只保留属于这一首的缓存地址（续播时由 autoResumeOnLaunchIfNeeded 预先放进来）。
        if let pending = pendingCachedStream, pending.trackID != track.id { pendingCachedStream = nil }
        if !isPromotedMix {
            // 后台切歌时先申请短暂后台执行租约，防止停止上一首音频引擎到新歌网络取链起播之间的空窗被系统挂起。
            beginBackgroundTransitionTask()
        }
        // Keep the old audio until replacement, but ignore all late item events.
        stopObservingItem()
        fadeTask?.cancel()
        isFadingOut = false
        directCustomStream = nil
        forceCustomDownloadOnce = false
        if !isPromotedMix {
            stopFLAC()
            customPlaybackFile = nil
        }
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        pendingAudioResourceLoader?.cancel()
        pendingAudioResourceLoader = nil
        scrobbleIfNeeded(completed: false)
        let isSameTrackReload = (currentTrack?.id == track.id && resumeAt > 0)
        currentTrack = track
        PrefetchExpiryStore.markPlayed(trackID: track.id)
        QQMusicAuth.shared.recordPlay(track: track)
        LocalPlayStatsStore.shared.recordPlay(track: track, accountScope: AccountStore.shared.offlineScope)
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = resumeAt
        duration = track.duration
        servedQuality = nil
        playingOffline = false
        borrowedPlatform = nil
        customSourcePlatform = nil
        isTrial = false
        if !isSameTrackReload {
            lyrics = nil
            catalogueChorus = []
            lyricsCursor.activeIndex = nil
        }
        scrobbled = false
        isPlaying = true
        isSwitchingTrack = !isPromotedMix && !isSameTrackReload
        if !isPromotedMix {
            // Before the URL is even resolved: holds the bars still rather than
            // letting them fall back to the decorative animation for the moment it
            // takes to find out whether this source can be tapped.
            AudioSpectrum.shared.beginPreparing()
        }
        resolveGeneration += 1
        let generation = resolveGeneration
        attemptedPlaybackSources.removeAll()
        playingAlternateSource = false
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        self.systemSession?.updateMetadata(for: track, duration: track.duration)
        if isPromotedMix {
            let gen = generation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.resolveGeneration == gen else { return }
                self.persistState()
            }
        } else {
            persistState()
        }

        if !isPromotedMix {
            armResolveWatchdog(track: track, generation: generation)
        }
        #if os(iOS)
        if let deck = promotedMix {
            promotedMix = nil
            installMix(deck, track: track, generation: generation)
        } else {
            Task { await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt, requestedQuality: quality) }
        }
        #else
        Task { await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt, requestedQuality: quality) }
        #endif
        Task {
            await loadLyrics(for: track, generation: generation)
        }
        Task {
            await loadChorus(for: track, generation: generation)
        }
        if isFMMode, !fmPlayingInsertion, radioMetadataPlatform(for: track) == .netease,
           track.album.picUrl?.isEmpty != false {
            Task {
                guard let details = try? await MusicAPI.songDetails(ids: [track.id], sourcePlatform: .netease),
                      let official = details.songs.first(where: { $0.id == track.id }),
                      generation == resolveGeneration, isFMMode,
                      let current = currentTrack, current.id == track.id else { return }
                let updated = current.preservingCover(from: official)
                if updated.album.picUrl != current.album.picUrl {
                    currentTrack = updated
                    self.systemSession?.updateMetadata(for: updated, duration: duration)
                }
            }
        }
    }

    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    private func activeOfficialPlatform(for track: Track, mode: PlaybackSources.Mode) -> MusicPlatform? {
        guard track.preferActiveOfficial, mode.allowsOfficial, let scope = offlineAccountScope,
              scope != AccountStore.guestScope else { return nil }
        return AccountStore.shared.activePlatform
    }

    private func matchActiveOfficial(_ track: Track, platform: MusicPlatform) async throws -> Track? {
        guard !track.isCloud, !track.artists.isEmpty, track.durationMS > 0 else { return nil }
        let query = track.name + " " + track.artists[0].name
        let candidates: [Track]
        switch platform {
        case .netease:
            candidates = try await MusicAPI.search(query, type: .songs, limit: 10, useActivePlatform: false).songs ?? []
        case .qq:
            candidates = await QQMusicAuth.shared.searchSongs(query: query, limit: 10)
        default:
            candidates = try await ExtraPlatformRouter.shared.search(query, type: .songs, limit: 10, offset: 0, platform: platform).songs ?? []
        }
        return candidates.first {
            !$0.isCloud && !$0.artists.isEmpty && $0.durationMS > 0 && PlaybackTrackMatch.matches(track, $0)
        }
    }

    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0, requestedQuality: AudioQuality? = nil) async {
        guard generation == resolveGeneration else {
            if let localLease { try? await OfflineStore.shared.release(localLease) }
            return
        }
        let preferred = requestedQuality ?? SettingsManager.shared.audioQuality
        let mode = PlaybackSources.shared.mode
        let origin = trackSourcePlatform(track)
        let activeOfficial = activeOfficialPlatform(for: track, mode: mode)
        let crossOfficial = activeOfficial.map { $0.source != origin } ?? false
        let provider = activeOfficial ?? origin.platform
        let accountScope = offlineAccountScope
        let quality = preferred.atMost(in: AudioQuality.choices(for: provider)).rawValue
        let bypassLocal = bypassLocalOnce
        bypassLocalOnce = false
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies && !bypassLocal
            && (activeOfficial == nil || usesOfflineQueue)
        lastResolveFailure = nil
        lastRefusalCode = nil
        let selected = selectedCustomStream
        selectedCustomStream = nil
        if skipsLocalCopies, let localLease { try? await OfflineStore.shared.release(localLease) }
        if !skipsLocalCopies {
            let preferLocal = SettingsManager.shared.preferLocal
            var lease = localLease == nil
                ? await LocalCopyFinder.lease(for: track, quality: preferLocal ? nil : preferred, accountScope: accountScope)
                : nil
            if lease == nil {
                lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease,
                                                  preferredQuality: preferred, anyQuality: usesOfflineQueue || preferLocal)
            }
            if let lease {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
        }
        guard generation == resolveGeneration else { return }

        if let selected, selected.trackID == track.id {
            if mode == .custom {
                // 同曲同档位下载过（含上次启动留下的文件）：直接播本地，零网络。
                let scope = offlineAccountScope ?? AccountStore.guestScope
                let persisted = forceCustomDownloadOnce ? nil
                    : (try? await CustomSourceResolver.sharedAudio(track: track, quality: selected.quality,
                                                                   accountScope: scope, createIfMissing: false)) ?? nil
                if let clip = persisted {
                    guard generation == resolveGeneration, scope == (offlineAccountScope ?? AccountStore.guestScope) else { return }
                    await installCustomAudio(clip, track: track, generation: generation, resumeAt: resumeAt)
                    return
                }
                if !forceCustomDownloadOnce {
                    let stream = selected.stream
                    await installCustomStream(stream, track: track, generation: generation, resumeAt: resumeAt)
                    // 边听边落盘：下次同条件直接命中本地文件。
                    Task { _ = try? await CustomSourceResolver.sharedAudio(track: track, quality: selected.quality,
                                                                          accountScope: scope, selected: stream) }
                    return
                }
                forceCustomDownloadOnce = false
                let file = try? await CustomSourceResolver.sharedAudio(track: track, quality: selected.quality,
                                                                       accountScope: scope, selected: selected.stream)
                guard generation == resolveGeneration, mode == PlaybackSources.shared.mode,
                      scope == (offlineAccountScope ?? AccountStore.guestScope) else { return }
                if let file { await installCustomAudio(file, track: track, generation: generation, resumeAt: resumeAt) }
                else { handleUnplayable(track) }
                return
            }
            let stream = selected.stream
            playingAlternateSource = true
            playingOffline = false
            borrowedPlatform = stream.scriptName
            customSourcePlatform = stream.sourcePlatform
            servedQuality = stream.quality
            if stream.isFLAC, let local = await Self.downloadBorrowedFLAC(stream.url, platform: "custom", trackID: track.id, quality: stream.quality) {
                guard generation == resolveGeneration else { return }
                installLocalFLACFile(local, for: track, generation: generation, durationSeconds: track.duration > 0 ? track.duration : nil, resumeAt: resumeAt, isCustomSource: true)
            } else {
                guard generation == resolveGeneration else { return }
                await installResolvedAsset(AVURLAsset(url: stream.url), for: track, generation: generation, durationMS: nil, remoteURL: stream.url, resourceLoader: nil, resumeAt: resumeAt, isCustomSource: true, formatHint: stream.format)
            }
            return
        }
        if !mode.allowsOfficial {
            if await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt, requested: preferred) { return }
            if generation == resolveGeneration { handleUnplayable(track) }
            return
        }

        if cacheEnabled {
            do {
                if let cached = try await AudioCache.shared.entry(
                    for: track.id,
                    requestedQuality: quality,
                ) {
                    let cachedMeetsPreferred: Bool = {
                        guard mode == .qualityPriority else { return true }
                        guard let served = cached.metadata.servedQuality.flatMap(AudioQuality.init(rawValue:)) else { return false }
                        return served.qualityRank >= preferred.qualityRank
                    }()
                    if cachedMeetsPreferred {
                        guard generation == resolveGeneration else { return }
                        let lease = await AudioCache.shared.retain(cached)
                        guard generation == resolveGeneration else {
                            releaseAudioCacheLease(lease)
                            return
                        }
                        await installCachedEntry(cached, lease: lease, for: track, generation: generation, resumeAt: resumeAt)
                        return
                    }
                }
            } catch {
                Self.resolveLog.warning("Audio cache lookup failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // 冷启动续播：上一轮的地址还新鲜，直接装 item，省掉一次取链。
        // 自动续播会预先把缓存地址放进 pendingCachedStream；手动点播放没人预载，
        // 这里补一次从文件加载（只认同一首，旧曲地址不用），手动起播同样省取链。
        // 地址已失效时 handleItemFailure 清缓存后重新取链。
        if activeOfficial != nil { pendingCachedStream = nil }
        if pendingCachedStream == nil, activeOfficial == nil, !bypassLocal,
           let cached = loadCachedStream(), cached.trackID == track.id {
            pendingCachedStream = cached
        }
        if !bypassLocal, let pending = pendingCachedStream, pending.trackID == track.id {
            pendingCachedStream = nil
            guard generation == resolveGeneration else { return }
            cachedStreamInUse = true
            servedQuality = pending.quality
            Self.resolveLog.info("Resuming from cached stream URL")
            let asset = AVURLAsset(url: pending.url)
            await installResolvedAsset(asset, for: track, generation: generation,
                                      durationMS: pending.timeMS, remoteURL: pending.url,
                                      resumeAt: resumeAt)
            return
        }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
            unavailableOffline(track, generation: generation)
            return
        }

        // 官方层：先做跨官方匹配，再按模式取链。
        let officialTrack = crossOfficial ? (try? await matchActiveOfficial(track, platform: provider)) : track
        guard generation == resolveGeneration, !Task.isCancelled,
              activeOfficial == nil || (accountScope == offlineAccountScope && mode == PlaybackSources.shared.mode) else { return }
        if crossOfficial && officialTrack == nil { lastResolveFailure = "当前登录平台暂无匹配歌曲" }

        if mode == .qualityPriority {
            // 音质优先：外层按档位从用户所选降到标准，每档内 官方 → 账号 → 自定义，实际档位不足一律视为失败。
            for tier in AudioQuality.descendingTiers(from: preferred) {
                guard generation == resolveGeneration, PlaybackSources.shared.mode == mode else { return }
                if await resolveSourceAtTier(tier, for: track, generation: generation, mode: mode,
                                             provider: provider, officialTrack: officialTrack,
                                             crossOfficial: crossOfficial, activeOfficial: activeOfficial,
                                             accountScope: accountScope, preferred: preferred,
                                             resumeAt: resumeAt) { return }
            }
            if generation == resolveGeneration { handleUnplayable(track) }
            return
        }

        if let official = await resolveOfficialPlayback(for: track, officialTrack: officialTrack, provider: provider,
                                                        crossOfficial: crossOfficial, preferred: preferred,
                                                        strictTier: nil, activeOfficial: activeOfficial,
                                                        generation: generation) {
            guard generation == resolveGeneration, !Task.isCancelled,
                  activeOfficial == nil || (accountScope == offlineAccountScope && mode == PlaybackSources.shared.mode) else { return }
            if official.isTrial {
                if await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt, requested: preferred) { return }
                guard generation == resolveGeneration else { return }
                isTrial = true
                ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段", bundle: AppLanguage.bundle))
            }
            await installOfficialPlayback(official, for: track, generation: generation,
                                          activeOfficial: activeOfficial, resumeAt: resumeAt)
            return
        }

        if await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt, requested: preferred) { return }
        guard generation == resolveGeneration else { return }
        if generation == resolveGeneration { handleUnplayable(track) }
    }

    /// 官方层解析结果。strictTier 为 nil 时沿用逐档回落，非 nil 时只请求该档。
    private struct OfficialPlayback {
        let url: URL
        let data: SongURLData?
        let servedQuality: String?
        let isFLAC: Bool
        let platform: ProviderSongSource
        let resolvedTrackID: Int?
        let requestedLevel: String
        var isTrial: Bool { data?.freeTrialInfo != nil }
    }

    /// 音质优先的外层单档入口：官方 → 其他已登录平台 → 自定义，只接受实际档位 >= tier 的结果。
    private func resolveSourceAtTier(_ tier: AudioQuality, for track: Track, generation: Int,
                                     mode: PlaybackSources.Mode, provider: MusicPlatform,
                                     officialTrack: Track?, crossOfficial: Bool,
                                     activeOfficial: MusicPlatform?, accountScope: String?,
                                     preferred: AudioQuality, resumeAt: TimeInterval) async -> Bool {
        // 每档都重新尝试所有账号：高档失败不代表这个账号在低档也拿不到。
        attemptedPlaybackSources.removeAll()
        if mode.allowsOfficial,
           let official = await resolveOfficialPlayback(for: track, officialTrack: officialTrack, provider: provider,
                                                        crossOfficial: crossOfficial, preferred: preferred,
                                                        strictTier: tier, activeOfficial: activeOfficial,
                                                        generation: generation) {
            guard generation == resolveGeneration, PlaybackSources.shared.mode == mode,
                  accountScope == offlineAccountScope else { return true }
            await installOfficialPlayback(official, for: track, generation: generation,
                                          activeOfficial: activeOfficial, resumeAt: resumeAt)
            return true
        }
        guard generation == resolveGeneration, PlaybackSources.shared.mode == mode else { return true }
        return await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt,
                                         requested: tier, exactTier: tier)
    }

    private func resolveOfficialPlayback(for track: Track, officialTrack: Track?, provider: MusicPlatform,
                                         crossOfficial: Bool, preferred: AudioQuality, strictTier: AudioQuality?,
                                         activeOfficial: MusicPlatform?, generation: Int) async -> OfficialPlayback? {
        guard provider.hasOfficialAudioStream else {
            let mode = PlaybackSources.shared.mode
            let hasAccountFallback = mode.allowsAccounts && !PlaybackSources.shared.savedAccounts(excluding: provider.source).isEmpty
            let hasCustomFallback = mode.allowsCustom && CustomSourceStore.shared.hasEnabledSources
            if mode == .official || (!hasAccountFallback && !hasCustomFallback) {
                lastResolveFailure = provider == .appleMusic
                    ? L("Apple Music 不提供官方音源，请启用其他平台或自定义音源")
                    : L("Spotify 不提供官方音源，请启用其他平台或自定义音源")
            } else {
                lastResolveFailure = L("其他平台或自定义音源未匹配到该歌曲")
            }
            return nil
        }
        guard let officialTrack else { return nil }
        let choices = AudioQuality.choices(for: provider)
        let clampedTier = preferred.atMost(in: choices)
        let requestedTier = strictTier.map { $0.atMost(in: choices) }
        if let strictTier, let requestedTier, requestedTier.qualityRank < strictTier.qualityRank {
            return nil   // 该平台没有这一档，直接判该档失败
        }
        let settingsQuality = (requestedTier ?? clampedTier).rawValue
        var resolvedURL: URL?
        var data: SongURLData?
        var resolvedServedQuality: String?
        var resolvedIsFLAC = false
        if provider == .qq {
            if let qqMeta = QQMusicAuth.shared.trackMeta(for: officialTrack.id) {
                if let qqResolved = await QQMusicAuth.shared.resolveAudio(
                    songmid: qqMeta.mid,
                    mediaMid: qqMeta.mediaMid,
                    preferredQuality: settingsQuality
                ), !crossOfficial || !qqResolved.url.path.lowercased().contains("trial") {
                    let servedRank = AudioQuality(rawValue: qqResolved.level)?.qualityRank ?? 0
                    if strictTier == nil || servedRank >= strictTier!.qualityRank {
                        resolvedURL = qqResolved.url
                        resolvedServedQuality = qqResolved.level
                        resolvedIsFLAC = qqResolved.fileType.lowercased() == "flac"
                            || qqResolved.url.pathExtension.lowercased() == "flac"
                            || qqResolved.url.absoluteString.lowercased().contains(".flac")
                    }
                }
            }
        } else {
            // 激活的是别的平台时，网易云会话已被清空，匿名请求 VIP 歌只回 30 秒试听。
            // 网易云的歌改用「保存的网易云账号」取直链，等同切回网易云再播。
            let savedNetease = provider == .netease && activeOfficial == nil ? SavedNeteaseSession.shared.client() : nil
            let client = savedNetease ?? .shared
            var servedRequest = settingsQuality
            let levels: [String] = if strictTier != nil {
                [settingsQuality]
            } else if provider.isExtraPlatform {
                MusicAPI.downloadFallbackLevels(from: settingsQuality)
            } else {
                MusicAPI.playbackFallbackLevels(from: settingsQuality)
            }
            var bestRank = Int.max
            for (rank, level) in levels.enumerated() {
                if rank >= bestRank { break }
                guard generation == resolveGeneration, !Task.isCancelled else { return nil }
                let result: SongURLData
                do {
                    guard let candidate = try await MusicAPI.songURL(ids: [officialTrack.id], level: level, using: client,
                                                                     useActivePlatform: activeOfficial != .netease && savedNetease == nil).first,
                          candidate.url != nil else { continue }
                    result = candidate
                } catch let error as KugouPlaybackError {
                    if generation == resolveGeneration, track.id == currentTrack?.id, lastResolveFailure == nil {
                        lastResolveFailure = error.localizedDescription
                    }
                    continue
                } catch { continue }
                if result.freeTrialInfo != nil {
                    // 试听不算成功：音质优先直接判该档失败；路径优先保留原有的试听兜底。
                    if strictTier != nil { continue }
                    if !crossOfficial, data == nil { data = result; servedRequest = level }
                    continue
                }
                let reported = result.level ?? result.servedQualityLevel(forRequested: level)
                if let strictTier {
                    let served = AudioQuality(rawValue: reported == "higher" ? "exhigh" : reported)
                        ?? AudioQuality(rawValue: result.servedQualityLevel(forRequested: level))
                    guard let served, served.qualityRank >= strictTier.qualityRank else { continue }
                    data = result
                    servedRequest = level
                    break
                }
                let actualRank = levels.firstIndex(of: reported == "higher" ? "exhigh" : reported) ?? rank
                if actualRank < bestRank {
                    data = result
                    servedRequest = level
                    bestRank = actualRank
                }
            }
            if let urlString = data?.url {
                if provider == .kugou {
                    resolvedURL = URL(string: urlString)
                } else {
                    resolvedURL = URL(string: urlString.replacingOccurrences(of: "http://", with: "https://"))
                }
            }
            resolvedServedQuality = data.map { $0.level.flatMap(AudioQuality.init(rawValue:))?.rawValue ?? $0.servedQualityLevel(forRequested: servedRequest) }
            resolvedIsFLAC = data?.type?.lowercased() == "flac"
        }
        guard generation == resolveGeneration, !Task.isCancelled else { return nil }
        guard let url = resolvedURL else { return nil }
        return OfficialPlayback(url: url, data: data, servedQuality: resolvedServedQuality, isFLAC: resolvedIsFLAC,
                                platform: provider.source, resolvedTrackID: officialTrack.id,
                                requestedLevel: settingsQuality)
    }

    /// 安装官方层已解析的直链（试听/档位判断已在调用方完成）。
    private func installOfficialPlayback(_ playback: OfficialPlayback, for track: Track, generation: Int,
                                         activeOfficial: MusicPlatform?, resumeAt: TimeInterval) async {
        guard generation == resolveGeneration else { return }
        playingOffline = false
        servedQuality = playback.servedQuality
        borrowedPlatform = playback.platform != AccountStore.shared.activePlatform.source ? playback.platform.displayTag : nil
        customSourcePlatform = nil

        // 无损 / Hi-Res / 母带：换帧精确边下边播引擎（见 FLACFilePlayer）。
        if playback.isFLAC, !isTrial {
            let qualityKey = playback.servedQuality ?? playback.requestedLevel
            installFLACSource(playback.url, for: track, platform: playback.platform.scopePrefix, quality: qualityKey,
                              generation: generation, durationMS: playback.data?.time, resumeAt: resumeAt,
                              resolvedTrackID: playback.resolvedTrackID)
            return
        }

        if !isTrial, activeOfficial == nil {
            self.saveCachedStream(CachedStream(trackID: track.id, url: playback.url, timeMS: playback.data?.time,
                                               quality: playback.servedQuality, savedAt: Date()))
        }
        await installResolvedAsset(AVURLAsset(url: playback.url), for: track, generation: generation,
                                   durationMS: playback.data?.time, remoteURL: playback.url, resumeAt: resumeAt)
    }

    /// 命中即播：用刚探测通过的地址直接起流，不再等整曲下载。
    private func installCustomStream(_ stream: CustomSourceResolver.ResolvedStream, track: Track, generation: Int,
                                     resumeAt: TimeInterval) async {
        directCustomStream = stream
        customPlaybackFile = nil
        playingAlternateSource = true
        playingOffline = false
        borrowedPlatform = stream.scriptName
        customSourcePlatform = stream.sourcePlatform
        servedQuality = stream.quality
        if stream.isFLAC {
            installFLACSource(stream.url, for: track, platform: "custom_\(stream.sourcePlatform)", quality: stream.quality,
                              generation: generation, durationMS: nil, resumeAt: resumeAt, isCustomSource: true)
            return
        }
        let asset = AVURLAsset(url: stream.url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": CustomSourceResolver.browserUserAgent]
        ])
        await installResolvedAsset(asset, for: track, generation: generation,
                                   durationMS: nil, remoteURL: stream.url, resourceLoader: nil, resumeAt: resumeAt,
                                   isCustomSource: true, formatHint: stream.format)
    }

    private func installCustomAudio(_ file: CustomSourceAudioFiles.Clip, track: Track, generation: Int, resumeAt: TimeInterval) async {
        directCustomStream = nil
        customPlaybackFile = file
        playingAlternateSource = true
        playingOffline = false
        borrowedPlatform = file.script
        customSourcePlatform = file.platform
        servedQuality = file.descriptor.identity.quality
        if file.descriptor.identity.format == .flac {
            installLocalFLACFile(file.url, for: track, generation: generation, durationSeconds: track.duration, resumeAt: resumeAt, isCustomSource: true)
        } else {
            await installResolvedAsset(AVURLAsset(url: file.url), for: track, generation: generation,
                                       durationMS: nil, resumeAt: resumeAt, isCustomSource: true, formatHint: file.descriptor.identity.format)
        }
    }

    private func loadAlternateSource(for track: Track, generation: Int, resumeAt: TimeInterval,
                                     requested: AudioQuality? = nil, exactTier: AudioQuality? = nil) async -> Bool {
        let settings = PlaybackSources.shared
        let mode = settings.mode
        guard generation == resolveGeneration, !track.isCloud, !usesOfflineQueue else { return false }
        if mode == .custom {
            let scope = offlineAccountScope ?? AccountStore.guestScope
            let quality = requested ?? SettingsManager.shared.audioQuality
            let failedOnce = forceCustomDownloadOnce
            forceCustomDownloadOnce = false
            if !failedOnce {
                let cacheEnabled = SettingsManager.shared.enableAudioCache
                // 同曲同档位已落盘：直接播本地整曲，零网络（关闭歌曲缓存时跳过）。
                if cacheEnabled,
                   let clip = try? await CustomSourceResolver.sharedAudio(track: track, quality: quality,
                                                                        accountScope: scope, createIfMissing: false),
                   generation == resolveGeneration, mode == settings.mode,
                   scope == (offlineAccountScope ?? AccountStore.guestScope) {
                    await installCustomAudio(clip, track: track, generation: generation, resumeAt: resumeAt)
                    return true
                }
                // 没落盘就命中即播：先流播出声；仅在开启歌曲缓存时整曲落盘。
                if await tryCustomSourceLayer(for: track, generation: generation, requested: requested,
                                              exactTier: nil, mode: mode, resumeAt: resumeAt) {
                    if cacheEnabled, let stream = directCustomStream {
                        let tier = quality == .higher ? .exhigh : quality
                        Task { _ = try? await CustomSourceResolver.sharedAudio(track: track, quality: tier,
                                                                              accountScope: scope, selected: stream) }
                    }
                    return true
                }
                return false
            }
            // 直连失败过一次：这次整曲下载完再播。
            guard let file = try? await CustomSourceResolver.sharedAudio(track: track, quality: quality,
                                                                        accountScope: scope, createIfMissing: true),
                  generation == resolveGeneration, mode == settings.mode,
                  scope == (offlineAccountScope ?? AccountStore.guestScope) else { return false }
            await installCustomAudio(file, track: track, generation: generation, resumeAt: resumeAt)
            return true
        }
        // 官方层之后固定是「其他已登录平台」先、自定义音源后（路径优先与音质优先一致）；
        // 显式的官方/账号模式由 allowsAccounts / allowsCustom 关掉对应层。
        if await tryAccountLayer(for: track, generation: generation, requested: requested,
                                 exactTier: exactTier, mode: mode, resumeAt: resumeAt) { return true }
        guard generation == resolveGeneration, settings.mode == mode else { return false }
        if await tryCustomSourceLayer(for: track, generation: generation, requested: requested,
                                      exactTier: exactTier, mode: mode, resumeAt: resumeAt) { return true }
        return false
    }

    /// 自定义音源层。exactTier 非 nil 时只接受实际档位 >= 该档的结果（低档视为该档失败）。
    private func tryCustomSourceLayer(for track: Track, generation: Int, requested: AudioQuality?,
                                      exactTier: AudioQuality?, mode: PlaybackSources.Mode,
                                      resumeAt: TimeInterval) async -> Bool {
        let settings = PlaybackSources.shared
        guard mode.allowsCustom, CustomSourceStore.shared.hasEnabledSources else { return false }
        let ceiling = requested ?? SettingsManager.shared.audioQuality
        // 命中即播：第一个通过验证且达标的候选立刻起播，不等这轮扫描收尾。
        let gate = CustomHitGate()
        let onCandidate: @MainActor @Sendable (CustomSourceResolver.Candidate) -> Void = { [weak self] candidate in
            guard let self, !gate.started,
                  generation == self.resolveGeneration,
                  PlaybackSources.shared.mode == mode else { return }
            if let exactTier, candidate.selectionTier.qualityRank < exactTier.qualityRank { return }
            gate.started = true
            gate.task = Task { await self.installCustomStream(candidate.stream, track: track,
                                                              generation: generation, resumeAt: resumeAt) }
        }
        let candidates = await CustomSourceResolver.availableQualities(track: track, ceiling: ceiling,
                                                                      exactTier: exactTier,
                                                                      firstFoundOnly: exactTier == nil,
                                                                      onCandidate: onCandidate)
        if gate.started {
            await gate.task?.value
            return true
        }
        // 回调一次都没能起播（例如扫描期间代次已变）：沿用聚合结果，保持原有行为。
        let best = exactTier.map { tier in
            candidates.filter { $0.selectionTier.qualityRank >= tier.qualityRank }
                .max { $0.selectionTier.qualityRank < $1.selectionTier.qualityRank }
        } ?? candidates.max { $0.selectionTier.qualityRank < $1.selectionTier.qualityRank }
        guard let resolved = best?.stream, generation == resolveGeneration, settings.mode == mode else { return false }
        await installCustomStream(resolved, track: track, generation: generation, resumeAt: resumeAt)
        return true
    }

    /// 「其他已登录平台」层。exactTier 非 nil 时只接受实际档位 >= 该档的结果。
    private func tryAccountLayer(for track: Track, generation: Int, requested: AudioQuality?,
                                 exactTier: AudioQuality?, mode: PlaybackSources.Mode,
                                 resumeAt: TimeInterval) async -> Bool {
        let settings = PlaybackSources.shared
        guard mode.allowsAccounts else { return false }
        let current = trackSourcePlatform(track)
        let active = AccountStore.shared.activePlatform
        // 「其他已登录平台」模式下，搜索切到别的平台只是拉取列表，本体仍在当前主平台中：
        // 排除当前主平台（active）而非搜索来源平台（current），并优先尝试 current 平台。
        let excluded = mode.allowsOfficial && activeOfficialPlatform(for: track, mode: mode) == nil ? current : active.source
        let queries = PlaybackTrackMatch.searchQueries(for: track)
        var candidates = await settings.rankedAccounts(excluding: excluded)
        if mode == .accounts { candidates = candidates.filter { $0.isMember == true } }
        let preferred = exactTier ?? requested ?? SettingsManager.shared.audioQuality
        // 两轮匹配：第一轮在所有候选账号中严格匹配歌手；仅当来源为 Spotify 且第一轮全部未命中时，
        // 第二轮启用跨语种歌手兜底（歌名 + 专辑/精确时长），避免翻唱在第一轮截胡有版权平台。
        let passes: [(queries: [String], crossScript: Bool)] = !current.platform.hasOfficialAudioStream
            ? [(queries, false), (PlaybackTrackMatch.crossScriptFallbackQueries(for: track), true)]
            : [(queries, false)]
        for pass in passes where !pass.queries.isEmpty {
            for account in candidates {
                guard generation == resolveGeneration, settings.mode == mode else { return false }
                let attemptKey = pass.crossScript ? "\(account.key)#cs" : account.key
                guard attemptedPlaybackSources.insert(attemptKey).inserted else { continue }
                var resolved: (url: URL, quality: String, durationSeconds: Double)? = nil
                for q in pass.queries {
                    guard generation == resolveGeneration, settings.mode == mode else { return false }
                    if let hit = try? await resolveSavedSource(account, track: track, query: q,
                                                               preferred: preferred, exactTier: exactTier,
                                                               allowCrossScriptArtist: pass.crossScript) {
                        resolved = hit
                        break
                    }
                }
                if let resolved,
                   let url = Optional(resolved.url), let quality = Optional(resolved.quality),
                   generation == resolveGeneration, settings.mode == mode,
                   exactTier == nil || (AudioQuality(rawValue: quality)?.qualityRank ?? -1) >= exactTier!.qualityRank,
                   settings.savedAccounts(excluding: excluded).contains(where: { $0.key == account.key && $0.credentials == account.credentials }) {
                    playingAlternateSource = true
                    playingOffline = false
                    borrowedPlatform = account.platform.displayTag
                    customSourcePlatform = nil
                    servedQuality = quality
                    let durationMS = Int((resolved.durationSeconds * 1000).rounded())
                    if Self.isLosslessQuality(quality) || url.pathExtension.lowercased() == "flac" {
                        if let local = await Self.downloadBorrowedFLAC(url, platform: account.platform.rawValue,
                                                                        trackID: track.id, quality: quality) {
                            installLocalFLACFile(local, for: track, generation: generation,
                                                 durationSeconds: resolved.durationSeconds, resumeAt: resumeAt)
                            return true
                        }
                    }
                    await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                               durationMS: durationMS,
                                               remoteURL: url, resourceLoader: nil, resumeAt: resumeAt)
                    return true
                }
            }
        }
        return false
    }

    func downloadFromMember(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        guard !track.isCloud, track.platformSong?.kugouCloud == nil else { throw OfflineAudioError.cloudUnsupported }
        let sources = PlaybackSources.shared
        let active = AccountStore.shared.activePlatform.source
        let candidates = await sources.rankedAccounts(excluding: active).filter { $0.isMember == true }
        let wanted = AudioQuality(rawValue: level) ?? .exhigh
        let query = track.name + " " + track.artistNames
        for account in candidates {
            try Task.checkCancellation()
            guard AccountStore.shared.activePlatform.source == active else { break }
            guard let found = try? await resolveSavedSource(account, track: track, query: query, preferred: wanted),
                  let quality = AudioQuality(rawValue: found.quality) else { continue }
            if let resource = try? await CustomSourceResolver.downloadResource(url: found.url, track: track, quality: quality,
                                                                              source: account.platform.rawValue, accountScope: accountScope) {
                try Task.checkCancellation()
                return resource
            }
        }
        throw OfflineAudioError.unavailable
    }

    private func resolveSavedSource(_ account: SavedPlaybackAccount, track: Track, query: String,
                                    preferred: AudioQuality, exactTier: AudioQuality? = nil,
                                    allowCrossScriptArtist: Bool = false) async throws -> (url: URL, quality: String, durationSeconds: Double)? {
        // 跨平台借源也跟随用户在设置里选的档位（此前一律 standard，才只能拿到标准音质）。
        let wantedQuality = preferred.atMost(in: AudioQuality.choices(for: account.platform.platform))
        let wantedLevel = wantedQuality.rawValue
        // 音质优先传 exactTier：该平台没有这一档就直接判失败，不去拿低档顶替。
        if let exactTier, wantedQuality.qualityRank < exactTier.qualityRank { return nil }
        let providerQuality: ProviderAudioQuality = {
            switch wantedQuality {
            case .hires, .jyeffect, .sky, .jymaster: return .hires
            case .lossless: return .lossless
            case .exhigh: return .exhigh
            case .higher, .standard: return .standard
            }
        }()
        let source: (String, String)?
        switch account.platform {
        case .netease:
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            let client = MusicClient(configuration: configuration, persistsCookies: false)
            client.setCookies(account.credentials)
            let result = try await MusicAPI.search(query, type: .songs, limit: 10, useActivePlatform: false, using: client)
            guard let song = result.songs?.first(where: { PlaybackTrackMatch.matches(track, $0, allowCrossScriptArtist: allowCrossScriptArtist) }) else { return nil }
            var found: (String, String)?
            let levels = exactTier == nil ? MusicAPI.playbackFallbackLevels(from: wantedLevel) : [wantedLevel]
            for level in levels {
                try Task.checkCancellation()
                guard let response = try? await MusicAPI.songURL(ids: [song.id], level: level, using: client, useActivePlatform: false).first,
                      response.freeTrialInfo == nil, response.code == 200, let rawUrl = response.url else { continue }
                let url = rawUrl.replacingOccurrences(of: "http://", with: "https://")
                let served = response.servedQualityLevel(forRequested: level)
                if let exactTier, (AudioQuality(rawValue: served)?.qualityRank ?? -1) < exactTier.qualityRank { continue }
                found = (url, served)
                break
            }
            source = found
        case .qq:
            source = await QQMusicAuth.shared.playbackFromSavedAccount(account, track: track, query: query, quality: wantedQuality, allowCrossScriptArtist: allowCrossScriptArtist)
                .map { ($0.url.absoluteString.replacingOccurrences(of: "http://", with: "https://"), $0.level) }
        case .kugou:
            let api = KugouMusicAPI(playbackCredentials: account.credentials)
            let songs = try await api.searchSongs(keyword: query, limit: 10)
            guard let song = songs.first(where: { PlaybackTrackMatch.matches(track, title: $0.name, artist: $0.artists,
                                                                           album: $0.album,
                                                                           durationMS: $0.duration * 1_000,
                                                                           allowCrossScriptArtist: allowCrossScriptArtist) }),
                  let result = try await api.songURLResult(song: song, quality: providerQuality) else { return nil }
            source = (result.url, result.quality?.rawValue ?? "standard")
        case .bodian:
            let api = BodianMusicAPI()
            try api.restore(account.credentials)
            let songs = try await api.searchSongs(keyword: query, limit: 10, offset: 0).songs
            guard let reference = songs.first(where: { PlaybackTrackMatch.matches(track, title: $0.name, artist: $0.artists,
                                                                                album: $0.album,
                                                                                durationMS: $0.duration * 1_000,
                                                                                allowCrossScriptArtist: allowCrossScriptArtist) })?.bodian else { return nil }
            let result = try await api.playback(reference, quality: wantedQuality)
            source = (result.url, result.quality.rawValue)
        case .qishui:
            let api = QishuiMusicAPI()
            try api.restore(account.credentials)
            source = try await api.firstPartyPlaybackForAlternateAccount(track: track, query: query, quality: wantedQuality).map { ($0.url, $0.level.rawValue) }
        case .spotify, .appleMusic:
            return nil
        }
        guard let source else { return nil }
        let localURL = account.platform == .qishui ? URL(string: source.0).flatMap { $0.isFileURL ? $0 : nil } : nil
        guard let url = localURL ?? PlaybackSources.mediaURL(source.0) else { return nil }
        // Reject previews or unusable links before replacing the current queue item.
        let asset = AVURLAsset(url: url)
        let duration = await withTaskGroup(of: Double?.self) { group in
            group.addTask { (try? await asset.load(.duration))?.seconds }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let duration, PlaybackTrackMatch.matches(track, title: track.name, artist: track.artistNames,
                                                     durationMS: duration * 1_000) else { return nil }
        return (url, source.1, duration)
    }

    // MARK: - FLAC source

    private func isLocalFLACFile(_ url: URL, formatHint: OfflineAudioFormat? = nil) -> Bool {
        formatHint == .flac || FLACParser.isFLACFile(at: url)
    }

    private func replacePlaybackLeases(
        resourceLoader: CachingAudioResourceLoader? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        beforeRelease: (() -> Void)? = nil
    ) {
        let previousResourceLoader = audioResourceLoader
        let previousCacheLease = audioCacheLease
        let previousOfflineLease = offlinePlaybackLease
        if resourceLoader != nil {
            pendingAudioResourceLoader = nil
        }
        audioResourceLoader = resourceLoader
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        beforeRelease?()
        previousResourceLoader?.cancel()
        if let previousCacheLease { releaseAudioCacheLease(previousCacheLease) }
        if let previousOfflineLease { Task { try? await OfflineStore.shared.release(previousOfflineLease) } }
    }

    private func installCachedEntry(
        _ cached: AudioCacheEntry,
        lease: UUID,
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval
    ) async {
        let sourcePlatform = trackSourcePlatform(track)
        playingOffline = false
        servedQuality = cached.metadata.servedQuality
        borrowedPlatform = sourcePlatform != AccountStore.shared.activePlatform.source ? sourcePlatform.displayTag : nil
        customSourcePlatform = nil
        if isLocalFLACFile(cached.fileURL) {
            installLocalFLACFile(
                cached.fileURL,
                for: track,
                generation: generation,
                durationSeconds: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return
        }
        await installResolvedAsset(
            AVURLAsset(url: cached.fileURL),
            for: track,
            generation: generation,
            durationMS: nil,
            cacheLease: lease,
            resumeAt: resumeAt
        )
    }

    /// 本地已下载或已缓存的完整 FLAC 文件：直接原位交给 `FLACFilePlayer` 按采样帧精确调度，
    /// 不走 `AVPlayer`（解决下载无损声画/歌词不同步），也不向 `Caches/FLAC` 额外拷贝任何字节。

    private static func isLosslessQuality(_ quality: String) -> Bool {
        ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(quality.lowercased())
    }

    /// 借来的 flac 整曲下载到 `Caches/FLAC`（按 平台_歌曲_档位 命名，可跨次复用）。
    private static func downloadBorrowedFLAC(_ remote: URL, platform: String, trackID: Int, quality: String) async -> URL? {
        if let cached = FLACFileStore.existingCache(platform: platform, trackID: trackID, quality: quality) {
            return cached
        }
        let destination = FLACFileStore.cacheURL(platform: platform, trackID: trackID, quality: quality)
        let part = FLACFileStore.partURL(for: destination)
        do {
            let (temp, response) = try await URLSession.shared.download(from: remote)
            guard let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) else {
                try? FileManager.default.removeItem(at: temp)
                return nil
            }
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: temp, to: part)
            FLACFileStore.commitPart(part, to: destination)
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return size > 65_536 ? destination : nil
        } catch {
            try? FileManager.default.removeItem(at: part)
            return nil
        }
    }

    private func installLocalFLACFile(
        _ localURL: URL,
        for track: Track,
        generation: Int,
        durationSeconds: TimeInterval?,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval,
        isCustomSource: Bool = false
    ) {
        guard generation == resolveGeneration else {
            if let cacheLease { releaseAudioCacheLease(cacheLease) }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return
        }
        if offlineLease == nil, !isTrial {
            playbackStream = PlaybackStream(
                trackID: track.id,
                url: localURL,
                quality: servedQuality,
                platform: track.platformSong?.source.platform,
                localFileURL: localURL,
                format: .flac,
                isCustomSource: isCustomSource || customPlaybackFile != nil || customSourcePlatform != nil
            )
        } else {
            playbackStream = nil
        }
        engine.pause()
        engine.replaceCurrentItem(with: nil)
        #if os(iOS)
        mixAnalysisURL = localURL
        #endif
        stopFLAC()
        replacePlaybackLeases(cacheLease: cacheLease, offlineLease: offlineLease)

        // 已下载歌曲同时清理可能残留在缓存目录里的同曲副本，确保零重复占用。
        if offlineLease != nil {
            FLACFileStore.removeCachedCopies(forTrackID: track.id)
            Task { try? await AudioCache.shared.remove(trackID: track.id) }
        }

        do {
            #if os(iOS)
            ensureAudioSessionActive()
            #endif
            let player = FLACFilePlayer()
            #if os(iOS)
            bindPlayingFormat(player)
            #endif
            player.onEnded = { [weak self] in self?.handleItemEnded() }
            player.onReadyToPlay = { [weak self] in
                guard let self, self.resolveGeneration == generation else { return }
                self.consecutiveFailures = 0
                self.markAudible(generation: generation)
                self.endBackgroundTransitionTask()
                self.systemSession?.updateElapsed(self.livePlaybackTime, rate: self.isPlaying ? 1 : 0)
            }
            player.setVolume(volume)
            try player.load(url: localURL, startAt: resumeAt, autoplay: isPlaying && !awaitingPair)
            flacPlayer = player

            let actualDuration = player.duration > 0 ? player.duration : (durationSeconds ?? 0)
            if (isCustomSource || playingAlternateSource || customSourcePlatform != nil),
               !isTrial, offlineLease == nil, player.duration > 0,
               AudioQualityCheck.isDurationMismatch(actual: player.duration, expected: track.duration) {
                Self.resolveLog.warning("Rejecting alternate FLAC due to duration mismatch: actual=\(player.duration, privacy: .public)s expected=\(track.duration, privacy: .public)s")
                stopFLAC()
                directCustomStream = nil
                if itemRetryGeneration != generation {
                    itemRetryGeneration = generation
                    playingAlternateSource = false
                    Task {
                        if await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt) { return }
                        if generation == resolveGeneration { handleUnplayable(track) }
                    }
                } else {
                    handleUnplayable(track)
                }
                return
            }
            if actualDuration > 0 {
                duration = actualDuration
                self.systemSession?.updateMetadata(for: track, duration: actualDuration)
            }
            isSwitchingTrack = false
            if isPlaying {
                scrobbleStartIfNeeded()
                fadeIn()
            }
            startFLACTimer()
        } catch {
            Self.resolveLog.warning("Local FLAC load failed: \(error.localizedDescription, privacy: .public)")
            if offlineLease != nil, itemRetryGeneration != generation {
                itemRetryGeneration = generation
                releaseCurrentPlaybackResources()
                playingOffline = false
                Task { await resolveAndLoad(track, generation: generation, skipsLocalCopies: true, resumeAt: resumeAt) }
            } else {
                handleUnplayable(track)
            }
        }
    }

    private func installFLACSource(_ url: URL, for track: Track, platform: String, quality: String,
                                   generation: Int, durationMS: Int?, resumeAt: TimeInterval, resolvedTrackID: Int? = nil,
                                   isCustomSource: Bool = false) {
        guard generation == resolveGeneration else { return }
        let remote = CDNHost.preferred(for: url)
        if !isTrial {
            playbackStream = PlaybackStream(trackID: track.id, url: remote, quality: quality,
                                            platform: track.platformSong?.source.platform,
                                            format: .flac,
                                            isCustomSource: isCustomSource || customSourcePlatform != nil)
        }
        let cacheURL = FLACFileStore.cacheURL(platform: platform, trackID: resolvedTrackID ?? track.id, quality: quality)
        #if os(iOS)
        mixAnalysisURL = FileManager.default.fileExists(atPath: cacheURL.path) ? cacheURL : remote
        #endif
        // 同一时刻只允许一路音源：先把 AVPlayer 那条彻底停掉，
        // 否则 mp3 还在播、FLAC 又起，就成了两首歌叠在一起。
        engine.pause()
        engine.replaceCurrentItem(with: nil)
        stopFLAC()
        replacePlaybackLeases()

        #if os(iOS)
        ensureAudioSessionActive()
        #endif
        let player = FLACFilePlayer()
        #if os(iOS)
        bindPlayingFormat(player)
        #endif
        player.onEnded = { [weak self] in self?.handleItemEnded() }
        player.onReadyToPlay = { [weak self] in
            guard let self, self.resolveGeneration == generation else { return }
            self.consecutiveFailures = 0
            self.markAudible(generation: generation)
            self.endBackgroundTransitionTask()
            self.systemSession?.updateElapsed(self.livePlaybackTime, rate: self.isPlaying ? 1 : 0)
        }
        player.onDuration = { [weak self] dur in
            guard let self, self.resolveGeneration == generation, dur > 0 else { return }
            self.duration = dur
            self.systemSession?.updateMetadata(for: track, duration: dur)
        }
        player.onError = { [weak self] error in
            guard let self, self.resolveGeneration == generation else { return }
            Self.resolveLog.warning("FLAC stream failed: \(error.localizedDescription, privacy: .public)")
            guard self.isPlaying else { self.stopFLAC(); self.endBackgroundTransitionTask(); return }
            let resumeAt = self.livePlaybackTime
            self.rearmResolveWatchdogAfterFailure(track: track, generation: generation)
            self.beginBackgroundTransitionTask()
            self.stopFLAC()
            if ConnectivityFailure.matches(error), self.itemRetryGeneration != generation {
                self.itemRetryGeneration = generation
                Task { await self.resolveAndLoad(track, generation: generation, skipsLocalCopies: true, resumeAt: resumeAt) }
                return
            }
            guard PlaybackSources.shared.mode.isAutomatic else {
                self.handleUnplayable(track)
                return
            }
            Task {
                if await self.loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt) { return }
                if self.resolveGeneration == generation { self.handleUnplayable(track) }
            }
        }
        player.setVolume(volume)
        flacPlayer = player

        if let ms = durationMS, ms > 0 {
            duration = TimeInterval(ms) / 1000
            self.systemSession?.updateMetadata(for: track, duration: duration)
        }
        isSwitchingTrack = false
        player.loadStream(remoteURL: remote, cacheURL: cacheURL, startAt: resumeAt, autoplay: isPlaying && !awaitingPair)
        if isPlaying {
            scrobbleStartIfNeeded()
            fadeIn()
        }
        startFLACTimer()
    }

    /// FLAC 分支的 0.2s 采样：使用 GCD `DispatchSourceTimer` 保证锁屏后台也不被主 RunLoop 休眠吞掉；
    /// 歌词每 tick 跟，进度条按 0.45s 更新，并执行完播兜底检查。
    private func startFLACTimer() {
        flacTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, let player = self.flacPlayer else { return }
                player.pollCompletionIfNeeded()
                guard self.flacPlayer === player, !self.isScrubbing else { return }
                let seconds = player.position
                guard seconds.isFinite else { return }
                if self.isPlaying, self.duration > 0 {
                    let remaining = self.duration - seconds
                    self.fadeOutIfNeeded(remaining: remaining)
                }
                if seconds > 0, let station = self.styleRadio, !self.fmPlayingInsertion, let track = self.currentTrack {
                    station.didPlay(track)
                }
                self.updateLyricsCursor(at: seconds)
                if abs(seconds - self.progress) > 0.45 {
                    self.progress = seconds
                    self.systemSession?.sampleElapsed(seconds, rate: self.isPlaying ? 1 : 0)
                }
                if self.isPlaying, self.lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) {
                    self.lastPlaybackCheckpoint = .now
                    self.persistState()
                }
            }
        }
        timer.resume()
        flacTimer = timer
    }

    private func stopFLAC() {
        flacTimer?.cancel()
        flacTimer = nil
        flacPlayer?.stop()
        flacPlayer = nil
    }

    // MARK: - 解析看门狗

    private func cancelResolveWatchdog() {
        resolveWatchdogTask?.cancel()
        resolveWatchdogTask = nil
    }

    /// 这一代已经出声：解除看门狗。旧代次的迟到回调不算数。
    private func markAudible(generation: Int) {
        guard generation == resolveGeneration else { return }
        audibleGeneration = generation
        cancelResolveWatchdog()
    }

    /// 切歌后等待设置秒数（默认 10 秒，设置「无源跳歌等待」可调）仍未出声
    /// 就判定解析失败，走 handleUnplayable 同款收尾
    /// （弹提示 + 自动跳下一首，连续失败上限不变）。解析链是官方→其他账号→
    /// 自定义逐层串行试的，单请求虽有超时，整链能拖几分钟，
    /// 个别整曲下载（借源 FLAC/自定义落盘）更是没有总时限；此前只有 item
    /// 装载后的 stall 检查，解析阶段挂住就无限卡、无提示也不跳歌。
    /// 手动暂停/中断会取消看门狗，恢复播放时重新武装；拖进度、双播放器
    /// 等待配对期间到点则顺延，不误跳。慢网络下超时还没出声的歌会被
    /// 跳过——这是「不无限卡」的取舍，出声后看门狗立即解除。
    private func armResolveWatchdog(track: Track, generation: Int) {
        cancelResolveWatchdog()
        guard audibleGeneration != generation else { return }
        resolveWatchdogTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(SettingsManager.shared.resolveWatchdogSeconds)) } catch { return }
            guard let self, generation == self.resolveGeneration,
                  self.currentTrack?.id == track.id, self.isPlaying,
                  self.audibleGeneration != generation else { return }
            if self.isScrubbing || self.awaitingPair {
                self.armResolveWatchdog(track: track, generation: generation)
                return
            }
            // 出声信号漏记时的兜底：新 item 已在播（切歌窗口里 engine 还挂着
            // 上一首，那时 isSwitchingTrack 为 true，不能算这一首出声）。
            if self.flacPlayer?.isPlaying == true
                || (!self.isSwitchingTrack && self.engine.timeControlStatus == .playing) {
                self.markAudible(generation: generation)
                return
            }
            self.resolveWatchdogTask = nil
            Self.resolveLog.warning("Resolve watchdog fired for track \(track.id); treating as unplayable")
            if self.lastResolveFailure == nil {
                self.lastResolveFailure = String(localized: "音源解析超时")
            }
            // 作废挂住的解析任务：它之后就算返回也不能再装载/重复弹提示，
            // 连续失败到上限停播时也不会被迟到的成功重新拉起。
            self.resolveGeneration += 1
            self.handleUnplayable(track)
        }
    }

    /// 已出声后中途失败、走重试/换源时重新武装：重试解析挂住同样不能无限卡。
    private func rearmResolveWatchdogAfterFailure(track: Track, generation: Int) {
        if audibleGeneration == generation { audibleGeneration = nil }
        armResolveWatchdog(track: track, generation: generation)
    }

    private func handleUnplayable(_ track: Track) {
        cancelResolveWatchdog()
        isSwitchingTrack = false
        consecutiveFailures += 1
        if !fmPlayingInsertion { styleRadio?.unavailable(track.id) }
        let reason = (track.noCopyright && lastResolveFailure == nil ? TrackPlayability.noCopyright.reason : lastResolveFailure)
            ?? track.playability(privilege: nil,
                                 isLoggedIn: AccountStore.shared.isLoggedIn,
                                 vipType: AccountStore.shared.vipType).reason
            ?? lastRefusalCode.map { String(localized: "网易云未给出播放地址（\($0)）", bundle: AppLanguage.bundle) }
        ToastCenter.shared.show(String(localized: "《\(track.name)》无法播放\(reason.map { "：\($0)" } ?? "")", bundle: AppLanguage.bundle))
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.markIdle()
        guard isPlaying else {
            endBackgroundTransitionTask()
            return
        }
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            beginBackgroundTransitionTask()
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
            endBackgroundTransitionTask()
            if let station = styleRadio { retryStyleAdvance(station) }
        }
    }

    /// 装载新的网络音源前，先把 FLAC 那条通道停掉（两路音源不能并存）。
    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async {
        // Skip a CDN host that just failed to connect (see CDNHost).
        let remote = CDNHost.preferred(for: url)

        // 直接交给 AVPlayer 取字节：中间那层自建字节范围加载器会在拖动时
        // 重排 Range、换到孪生 CDN 再拼接，AVPlayer 的时钟就和实际播出的帧脱钩，
        // 表现为「进度条到位、声音没到位」（高档位文件大时才明显）。缓存仍然
        // 服务于已下载 / 整首缓存的条目（loadFallbackCache 走本地文件）。
        let asset = AVURLAsset(url: remote)

        await installResolvedAsset(
            asset,
            for: track,
            generation: generation,
            durationMS: durationMS,
            remoteURL: remote,
            resourceLoader: nil,
            resumeAt: resumeAt
        )
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(
                for: track.id,
            ) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            await installCachedEntry(cached, lease: lease, for: track, generation: generation, resumeAt: resumeAt)
            return true
        } catch {
            Self.resolveLog.warning("Audio cache fallback lookup failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        resourceLoader: CachingAudioResourceLoader? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0,
        isCustomSource: Bool = false,
        formatHint: OfflineAudioFormat? = nil
    ) async {
        // Resolve the audio track before the item goes live: an audio mix attached
        // after playback starts is silently ignored. The one tap now drives both
        // the spectrum and iOS equalizer, so local/cache/offline assets take the
        // same path as remote streams. Unsupported sources still play untouched.
        let (assetTrack, sourceRate) = await loadAudioTrack(from: asset, timeout: 2)
        guard generation == resolveGeneration,
              resourceLoader.map({ pendingAudioResourceLoader === $0 }) ?? true else {
            resourceLoader?.cancel()
            if let cacheLease {
                releaseAudioCacheLease(cacheLease)
            }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return
        }

        // 记住这条流：同档位下载直接复用它，避免下载接口把母带降成无损或重新解析拿到不同音源。
        if offlineLease == nil, !isTrial {
            let streamURL = remoteURL ?? asset.url
            let extFormat = formatHint ?? OfflineAudioFormat(rawValue: streamURL.pathExtension.lowercased())
            let localFile: URL? = asset.url.isFileURL ? asset.url : nil
            playbackStream = PlaybackStream(
                trackID: track.id,
                url: streamURL,
                quality: servedQuality,
                platform: track.platformSong?.source.platform,
                localFileURL: localFile,
                format: extFormat,
                isCustomSource: isCustomSource || customPlaybackFile != nil || customSourcePlatform != nil
            )
        } else {
            playbackStream = nil
        }

        stopFLAC()
        stopObservingItem()
        #if os(iOS)
        itemSampleRate = sourceRate
        mixAnalysisURL = remoteURL ?? asset.url
        #endif
        let item = AVPlayerItem(asset: asset)
        if let assetTrack,
           let mix = AudioSpectrum.shared.makeAudioMix(for: assetTrack) {
            item.audioMix = mix
        } else {
            AudioSpectrum.shared.markUntappable()
        }

        observeItem(item, track: track, generation: generation, remoteURL: remoteURL, durationMS: durationMS)
        replacePlaybackLeases(
            resourceLoader: resourceLoader,
            cacheLease: cacheLease,
            offlineLease: offlineLease
        ) { [self] in
            pairSeeking = resumeAt > 0
            engine.replaceCurrentItem(with: item)
        }
        if resumeAt > 0 {
            // The item's own length when known; the published duration may
            // still belong to the previous song or be unknown.
            let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
            let time = CMTime(seconds: length > 0.1 ? min(resumeAt, length - 0.1) : resumeAt, preferredTimescale: 600)
            _ = await engine.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            guard generation == resolveGeneration, engine.currentItem === item else { return }
        }
        pairSeeking = false
        if isPlaying && !awaitingPair {
            #if os(iOS)
            ensureAudioSessionActive()
            matchCurrentUSBRate()
            #endif
            engine.isMuted = false
            if isDLNAMuted {
                engine.volume = 0
            } else if engine.volume < 0.01 && volume > 0 {
                engine.volume = volume
            }
            engine.play()
            scrobbleStartIfNeeded()
        } else {
            endBackgroundTransitionTask()
        }

        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            self.systemSession?.updateMetadata(for: track, duration: duration)
        }
        fadeIn()
    }

    private func cancelStallCheck() {
        stallTask?.cancel()
        stallTask = nil
    }

    private func stopObservingItem() {
        #if os(iOS)
        rateProbe?.cancel()
        rateProbe = nil
        itemSampleRate = nil
        #endif
        itemObservations.removeAll()
        cancelStallCheck()
        isBuffering = false
    }

    private func observeItem(_ item: AVPlayerItem, track: Track, generation: Int,
                             remoteURL: URL?, durationMS: Int?) {
        // A retry may replace an item without changing the track or generation.
        let fail: @MainActor (Error?) -> Void = { [weak self, weak item] error in
            guard let self, let item, self.engine.currentItem === item else { return }
            self.handleItemFailure(track: track, generation: generation, remoteURL: remoteURL,
                                   durationMS: durationMS, error: error)
        }
        item.publisher(for: \.status, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                if status == .failed {
                    fail(item?.error)
                    return
                }
                guard status == .readyToPlay, let self, let item,
                      self.engine.currentItem === item,
                      self.resolveGeneration == generation,
                      (self.playingAlternateSource || self.customSourcePlatform != nil || self.playbackStream?.isCustomSource == true),
                      !self.isTrial, !self.playingOffline else { return }
                let actual = item.duration.seconds
                if AudioQualityCheck.isDurationMismatch(actual: actual, expected: track.duration) {
                    Self.resolveLog.warning("Rejecting alternate stream due to duration mismatch: actual=\(actual, privacy: .public)s expected=\(track.duration, privacy: .public)s")
                    self.directCustomStream = nil
                    fail(URLError(.cannotDecodeContentData))
                }
            }.store(in: &itemObservations)

        let center = NotificationCenter.default
        center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { note in fail(note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error) }
            .store(in: &itemObservations)
        center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] _ in
                guard let self, let item, self.engine.currentItem === item,
                      self.resolveGeneration == generation else { return }
                self.handleItemEnded()
            }.store(in: &itemObservations)

        let stalls = center.publisher(for: AVPlayerItem.playbackStalledNotification, object: item)
            .map { _ in true }
        engine.publisher(for: \.timeControlStatus, options: [.initial, .new])
            .map { _ in false }
            .merge(with: stalls)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] stalled in
                guard let self, let item, self.engine.currentItem === item,
                      self.resolveGeneration == generation else { return }
                let state = self.engine.timeControlStatus
                let waiting = self.isPlaying && (state == .waitingToPlayAtSpecifiedRate || stalled)
                if self.isBuffering != waiting { self.isBuffering = waiting }
                guard waiting else {
                    self.cancelStallCheck()
                    if state == .playing && self.isPlaying { self.itemStarted(generation: generation) }
                    return
                }
                guard remoteURL != nil, self.stallTask == nil else { return }
                self.beginBackgroundTransitionTask()
                let position = self.progress
                self.systemSession?.updateElapsed(position, rate: 0)
                self.stallTask = Task { @MainActor [weak self, weak item] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    guard let self, let item, self.engine.currentItem === item,
                          self.resolveGeneration == generation, self.isPlaying else { return }
                    self.stallTask = nil
                    if self.engine.timeControlStatus == .playing && self.progress != position {
                        self.isBuffering = false
                        self.itemStarted(generation: generation)
                        return
                    }
                    fail(URLError(.timedOut))
                }
            }.store(in: &itemObservations)
    }

    private func itemStarted(generation: Int) {
        markAudible(generation: generation)
        isSwitchingTrack = false
        consecutiveFailures = 0
        endBackgroundTransitionTask()
        self.systemSession?.updateElapsed(progress, rate: 1)
        // 借来的音源和原平台元数据时长可能不是一个文件（加长版/不同母带），
        // 一旦拿到真实时长就按它走，进度条与歌词才对得上。
        guard playingAlternateSource,
              let seconds = engine.currentItem?.duration.seconds,
              seconds.isFinite, seconds > 1,
              abs(seconds - duration) > 1 else { return }
        duration = seconds
    }

    /// An upstream stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?
    ) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }

        guard isPlaying else {
            engine.replaceCurrentItem(with: nil)
            releaseCurrentPlaybackResources()
            isSwitchingTrack = false
            endBackgroundTransitionTask()
            return
        }
        rearmResolveWatchdogAfterFailure(track: track, generation: generation)
        beginBackgroundTransitionTask()
        if cachedStreamInUse {
            cachedStreamInUse = false
            self.clearCachedStream()
            let resumeAt = progress
            Self.resolveLog.info("Cached stream URL failed; re-resolving")
            startPlaying(track, resumeAt: resumeAt)
            return
        }

        engine.replaceCurrentItem(with: nil)
        let failedSharedAudio = customPlaybackFile != nil
        let failedOfflineFile = playingOffline
        let failedDirectCustom = directCustomStream != nil
        directCustomStream = nil
        releaseCurrentPlaybackResources()
        if failedDirectCustom {
            // A new generation here would keep resetting the retry budget on a dead URL.
            guard itemRetryGeneration != generation else { handleUnplayable(track); return }
            itemRetryGeneration = generation
            playingAlternateSource = false
            let resumeAt = progress
            Task {
                guard generation == resolveGeneration else { return }
                forceCustomDownloadOnce = true
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: true, resumeAt: resumeAt)
            }
            return
        }
        if failedSharedAudio {
            handleUnplayable(track)
            return
        }
        if failedOfflineFile, itemRetryGeneration != generation {
            itemRetryGeneration = generation
            let resumeAt = progress
            playingOffline = false
            Task { await resolveAndLoad(track, generation: generation, skipsLocalCopies: true, resumeAt: resumeAt) }
            return
        }
        let connectivity = error.map(ConnectivityFailure.matches) ?? false
        if playingAlternateSource || (!connectivity && PlaybackSources.shared.mode.isAutomatic) {
            playingAlternateSource = false
            let resumeAt = progress
            Task {
                if await loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt) { return }
                if generation == resolveGeneration { handleUnplayable(track) }
            }
            return
        }

        guard itemRetryGeneration != generation else {
            if connectivity && usesOfflineQueue {
                handleConnectivityItemFailure(track: track, generation: generation)
                return
            }
            handleUnplayable(track)
            return
        }
        itemRetryGeneration = generation
        let twin = remoteURL.flatMap { url in
            error.flatMap { CDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        Task {
            if let twin {
                await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                Self.resolveLog.warning("Audio cache could not release its playback lease: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        cancelMix()
        stopObservingItem()
        stopFLAC()
        customPlaybackFile = nil
        let resourceLoader = audioResourceLoader
        let cacheLease = audioCacheLease
        audioResourceLoader = nil
        audioCacheLease = nil
        resourceLoader?.cancel()
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    /// Resolves the asset's audio track, giving up after `timeout` so a slow or
    /// uncooperative source delays playback no longer than it would today.
    private func loadAudioTrack(from asset: AVURLAsset, timeout: TimeInterval) async -> (AVAssetTrack?, Double?) {
        // A task group waits for loadTracks even after cancellation. Only the
        // optional track and format probe should time out, not playback itself.
        let (tracks, result) = AsyncStream<(AVAssetTrack, Double?)>.makeStream()
        var resolvedTrack: AVAssetTrack?
        let probe = Task {
            if let track = try? await asset.loadTracks(withMediaType: .audio).first {
                resolvedTrack = track
                var rate: Double?
                #if os(iOS)
                if Self.usbOutput != nil { rate = await Self.sourceRate(track) }
                #endif
                result.yield((track, rate))
            }
            result.finish()
        }
        let timer = Task {
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            result.finish()
        }
        defer { probe.cancel(); timer.cancel() }
        var iterator = tracks.makeAsyncIterator()
        if let result = await iterator.next() { return result }
        return (resolvedTrack, nil)
    }

    private func usesRadioLyrics(for track: Track) -> Bool {
        isFMMode && !fmPlayingInsertion && currentTrack?.id == track.id
    }

    private func radioMetadataPlatform(for track: Track) -> MusicPlatform {
        if let radioPlatform { return radioPlatform }
        if let source = track.platformSong?.source, let provider = MusicPlatform(rawValue: source.rawValue) { return provider }
        return QQMusicAuth.shared.trackMeta(for: track.id) == nil ? .netease : .qq
    }

    func availableLyricsSources(for track: Track) -> [LyricsSourcePreference] {
        usesRadioLyrics(for: track) ? [.auto] : LyricsSourcePreference.allCases
    }

    @Published private(set) var lyricsSourceVersion: Int = 0

    func lyricsSource(for track: Track) -> LyricsSourcePreference {
        _ = lyricsSourceVersion
        return usesRadioLyrics(for: track) ? .auto : FallbackLyricsService.source(for: track)
    }

    func selectLyricsSource(_ source: LyricsSourcePreference, for track: Track) {
        if !usesRadioLyrics(for: track) {
            FallbackLyricsService.setSource(source, for: track)
            lyricsSourceVersion &+= 1
        }
        let targetKey = FallbackLyricsService.storageKey(for: track)
        let currentKey = currentTrack.flatMap(FallbackLyricsService.storageKey(for:))
        guard currentTrack?.id == track.id && (targetKey == nil || targetKey == currentKey) else {
            ToastCenter.shared.show("已设为：\(source.title)")
            return
        }
        let gen = resolveGeneration
        Task { [weak self] in
            guard let self else { return }
            let loaded = await self.loadLyrics(for: track, generation: gen, forceReload: true)
            guard self.resolveGeneration == gen, self.currentTrack?.id == track.id else { return }
            if loaded {
                ToastCenter.shared.show("歌词来源已切换为：\(source.title)")
            } else {
                ToastCenter.shared.show("\(source.title) 未找到该歌曲歌词")
            }
        }
    }

    private func loadChorus(for track: Track, generation: Int) async {
        let segments = await ChorusService.shared.segments(for: track)
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        catalogueChorus = segments
    }

    private func applyLyrics(_ response: LyricResponse, for track: Track) {
        let parsed = LyricsParser.parse(response)
        if let station = styleRadio, !fmPlayingInsertion, let text = response.lrc?.lyric {
            station.observeLyrics(text, id: track.id)
        }
        lyrics = parsed
        let hint = [track.name, track.album.name, response.lrc?.lyric ?? ""].joined(separator: " ")
        supplementReadings(parsed, trackID: track.id, hint: hint)
    }

    func requestJyutping() {
        guard let lyrics, lyrics.canRequestJyutping, let id = currentTrack?.id else { return }
        manualJyutpingTrack = id
        supplementReadings(lyrics, trackID: id, hint: "")
    }

    private func supplementReadings(_ parsed: ParsedLyrics, trackID: Int, hint: String) {
        readingTask?.cancel()
        let forced = manualJyutpingTrack == trackID
        let durationMS = currentTrack?.durationMS ?? 0
        readingTask = Task { [weak self] in
            let result = await LyricReadings.shared.supplement(parsed, hint: hint, forceYue: forced, durationMS: durationMS)
            guard !Task.isCancelled, let self, self.currentTrack?.id == trackID,
                  self.lyrics == parsed, result != parsed else { return }
            self.lyrics = result
        }
    }

    @discardableResult
    private func loadLyrics(for track: Track, generation: Int, forceReload: Bool = false) async -> Bool {
        let requestID = UUID()
        lyricRequestID = requestID
        isLoadingLyrics = true
        defer {
            if requestID == lyricRequestID, generation == resolveGeneration {
                isLoadingLyrics = false
            }
        }
        let scope = offlineAccountScope
        let radio = usesRadioLyrics(for: track)
        let manualSource = lyricsSource(for: track)
        var cachedQQ: LyricResponse?
        if !forceReload && (manualSource == .auto || manualSource == .qq) && (!radio || usesOfflineQueue), let scope,
           let saved = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: scope),
           FallbackLyricsService.hasUsableLyrics(saved) {
            guard requestID == lyricRequestID, generation == resolveGeneration else { return false }
            if let timing = saved.qqWordTiming, !timing.isEmpty { cachedQQ = saved }
            if manualSource == .auto || saved.qqWordTiming != nil {
                applyLyrics(saved, for: track)
                updateLyricsCursor(at: progress)
            }
        }
        guard !usesOfflineQueue else { return lyrics != nil }
        var fromQQ = manualSource == .qq
        var response: LyricResponse?
        if manualSource != .auto {
            response = await FallbackLyricsService.resolve(for: track, source: manualSource)
        } else {
            if radio {
                let platform = radioMetadataPlatform(for: track)
                switch platform {
                case .netease:
                    response = try? await MusicAPI.withNeteaseRecommendationSession {
                        try await MusicAPI.lyric(id: track.id)
                    }
                case .qq:
                    if let meta = QQMusicAuth.shared.trackMeta(for: track.id) {
                        fromQQ = true
                        response = await QQMusicAuth.shared.fetchLyrics(songmid: meta.mid)
                    }
                case .kugou, .qishui, .bodian, .spotify, .appleMusic:
                    response = try? await ProviderPlatformOverride.runHome(as: platform) {
                        try await ExtraPlatformRouter.shared.lyric(id: track.id)
                    }
                }
            } else if let qqMeta = QQMusicAuth.shared.trackMeta(for: track.id) {
                fromQQ = true
                response = await QQMusicAuth.shared.fetchLyrics(songmid: qqMeta.mid)
            } else if QQMusicAuth.shared.isActivePlatform {
                response = nil
            } else {
                response = try? await MusicAPI.lyric(id: track.id)
            }
            // 官方暂无歌词时再自动配对；电台不改变单曲原有的手动来源设置，且仅绑定到该单曲。
            if !FallbackLyricsService.hasUsableLyrics(response) {
                if let matched = await FallbackLyricsService.resolveWithSource(for: track) {
                    fromQQ = matched.source == .qq
                    response = matched.response
                    let trackKey = FallbackLyricsService.storageKey(for: track)
                    let activeKey = currentTrack.flatMap(FallbackLyricsService.storageKey(for:))
                    if !radio, requestID == lyricRequestID, generation == resolveGeneration, trackKey != nil, trackKey == activeKey {
                        FallbackLyricsService.setSource(matched.source, for: track)
                        lyricsSourceVersion &+= 1
                    }
                }
            }
        }
        guard requestID == lyricRequestID, generation == resolveGeneration else { return false }
        guard var response, FallbackLyricsService.hasUsableLyrics(response) else {
            if forceReload {
                lyrics = nil
                updateLyricsCursor(at: progress)
            }
            return false
        }
        if fromQQ && response.yrc == nil {
            response.qqWordTiming = cachedQQ?.lrc?.lyric == response.lrc?.lyric ? (cachedQQ?.qqWordTiming ?? "") : ""
        }
        applyLyrics(response, for: track)
        updateLyricsCursor(at: progress)
        saveLastLyricsSnapshot(trackID: track.id, scope: scope, response: response)
        // 歌词文本很小：听过就缓存，不依赖「歌曲缓存」开关或是否已下载。
        if let scope {
            await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: response, scope: scope)
        }
        // Never delay a successful QQ source switch while looking for word timings.
        if response.qqWordTiming == "", requestID == lyricRequestID, generation == resolveGeneration {
            Task { [weak self, response] in
                guard let timing = await FallbackLyricsService.wordTimingForQQ(track), !timing.isEmpty,
                      let self, requestID == self.lyricRequestID, generation == self.resolveGeneration,
                      self.currentTrack?.id == track.id, self.offlineAccountScope == scope else { return }
                var timed = response
                timed.qqWordTiming = timing
                self.applyLyrics(timed, for: track)
                self.updateLyricsCursor(at: self.progress)
                self.saveLastLyricsSnapshot(trackID: track.id, scope: scope, response: timed)
                if let scope {
                    await OfflineMetadataStore.shared.keepPlaybackData(track: track, lyrics: timed, scope: scope)
                }
            }
        }
        return true
    }

    // MARK: - Offline playback

    /// Downloads belong to one account; see `activateAccount`.
    /// 当前这首声音实际来自哪个平台，用来选官方的音质叫法。
    /// 自定义音源优先认它背后接的平台（聆澜接 QQ 就按 QQ 的「臻品母带 2.0」叫）。
    var qualityPlatform: MusicPlatform? {
        if let key = customSourcePlatform, let platform = MusicPlatform(lxKey: key) { return platform }
        if let tag = borrowedPlatform, let platform = MusicPlatform(displayTag: tag) { return platform }
        if playingOffline, let track = currentTrack {
            if let source = track.platformSong?.source { return source.platform }
            if track.album.qqMid != nil || QQMusicAuth.shared.trackMeta(for: track.id) != nil { return .qq }
            return .netease
        }
        return Theme.activePlatform
    }

    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    private func nextCandidates(limit: Int = .max) -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isRadioSession, repeatAll: wrapsQueue, limit: limit)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $styleRadio.map { _ in }.eraseToAnyPublisher(),
            $repeatPassesLeft.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$preferLocal.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$preloadCount.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$preloadWifiOnly.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
    }

    #if os(iOS)
    func prepareNextLockScreenCover() {
        guard #available(iOS 26.0, *), systemSession != nil else { return }
        guard SettingsManager.shared.lockScreenArtworkEnabled, isPlaying, currentTrack != nil,
              !repeatsCurrentPass || isRadioSession, sleepTimer.state != .endOfCurrentTrack else {
            LockScreenArtworkStore.shared.prepareNext(nil)
            return
        }
        let next = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex,
            inserted: playNextList, fm: fmUpcoming, isFM: isRadioSession, repeatAll: wrapsQueue, limit: 1).first
        let cover = next?.track.album.picUrl
        LockScreenArtworkStore.shared.prepareNext(cover?.isEmpty == false ? cover?.resizedImageURL(1024) : nil)
    }

    func mixPreloadSettingChanged() {
        cancelMix()
        scheduleUpdatePrefetch()
    }
    #endif

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    private func updatePrefetch() {
        #if os(iOS)
        if systemSession != nil { prepareNextLockScreenCover() }
        Task { await PrefetchExpiryStore.purgeExpiredIfNeeded() }
        let preloadCount = SettingsManager.shared.preloadCount
        let wifiOnly = SettingsManager.shared.preloadWifiOnly
        // 默认 1 首（或开启「仅 Wi-Fi」且当前为移动数据）：仅保留最后 20 秒的 checkMix 预加载。
        let networkAllowed = networkState.connected && (!wifiOnly || (!networkState.expensive && !networkState.constrained))
        guard preloadCount >= 2, isPlaying, !isBuffering, SettingsManager.shared.enableAudioCache,
              networkAllowed, let current = currentTrack else {
            queuePrefetcher.update(nil)
            return
        }
        let upcoming = Array(nextCandidates().prefix(preloadCount).map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let scope = offlineAccountScope
        let pending = Set(DownloadManager.shared.pendingJobs.filter { $0.accountScope == scope }.map(\.track.id))
        queuePrefetcher.update(.init(scope: scope, currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.audioQuality.rawValue,
                                     pendingDownloadTrackIDs: pending, maxTracks: preloadCount, allowMetered: !wifiOnly,
                                     preferLocal: SettingsManager.shared.preferLocal))
        #else
        guard isPlaying, !isBuffering, SettingsManager.shared.enableAudioCache, let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { queuePrefetcher.update(nil); return }
        let mode = PlaybackSources.shared.mode
        let upcoming = PrefetchLimits().window(nextCandidates().map(\.track).filter {
            activeOfficialPlatform(for: $0, mode: mode) == nil
        })
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let scope = offlineAccountScope
        let pending = Set(DownloadManager.shared.pendingJobs.filter { $0.accountScope == scope }.map(\.track.id))
        queuePrefetcher.update(.init(scope: scope, currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.audioQuality.rawValue,
                                     pendingDownloadTrackIDs: pending))
        #endif
    }

    /// 普通在线播放只取同档下载，离线队列和本地优先允许其他档位。
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     preferredQuality: AudioQuality? = nil, anyQuality: Bool = false) async -> OfflinePlaybackLease? {
        let scope = offlineAccountScope
        let targetQuality = preferredQuality ?? SettingsManager.shared.audioQuality
        var lease = lease
        if lease == nil, let scope {
            let ignoreQuality = anyQuality && SettingsManager.shared.preferLocal
            lease = try? await OfflineStore.shared.acquire(accountScope: scope, trackID: track.id,
                preferredQuality: ignoreQuality ? nil : targetQuality.rawValue,
                allowLowerQuality: anyQuality,
                sameLevelOnly: !anyQuality)
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration, scope == offlineAccountScope,
              lease.descriptor.identity.accountScope == scope else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        playingOffline = true
        borrowedPlatform = nil
        customSourcePlatform = nil
        servedQuality = lease.localQuality
        if isLocalFLACFile(lease.url, formatHint: lease.descriptor.identity.format) {
            installLocalFLACFile(
                lease.url,
                for: track,
                generation: generation,
                durationSeconds: lease.descriptor.duration,
                offlineLease: lease,
                resumeAt: resumeAt
            )
            return
        }
        await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        armResolveWatchdog(track: track, generation: recovery)
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        endBackgroundTransitionTask()
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        self.systemSession?.updateElapsed(progress, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        let scope = offlineAccountScope
        let pendingIDs = playNextList.map(\.id)
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates, scope: scope,
                quality: SettingsManager.shared.audioQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation,
                  self.offlineAccountScope == scope else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.endBackgroundTransitionTask()
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                self.systemSession?.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate),
                  !self.isRadioSession || self.playNextList.map(\.id) == pendingIDs else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index):
                self.fmPlayingInsertion = self.isRadioSession
                self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index):
                self.fmPlayingInsertion = false
                self.playNextList.removeAll()
                self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲", bundle: AppLanguage.bundle)) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        return (try? await AudioCache.shared.fallbackEntry(for: trackID)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    /// Downloads belong to one account. Audio leased under the previous
    /// account stops, and the offline queue scan starts over.
    func activateAccount(scope: String?) {
        Self.primary.activateDeck(scope: scope)
        Self.secondary?.activateDeck(scope: scope)
    }

    private func activateDeck(scope: String?) {
        guard offlineActivatedScope != scope else { return }
        offlineActivatedScope = scope
        finishStationRequest()
        if !fmUpcoming.isEmpty { fmUpcoming = [] }
        if !fmHistory.isEmpty { fmHistory = [] }
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        scheduleUpdatePrefetch()
        guard offlinePlaybackLease != nil else { return }
        endBackgroundTransitionTask()
        resolveGeneration += 1
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()
        isPlaying = false
        self.systemSession?.updateElapsed(progress, rate: 0)
    }

    // MARK: - Scrobble

    private func scrobbleStartIfNeeded() {
        guard let track = currentTrack, !startScrobbled else { return }
        startScrobbled = true
        let sourceID = source.sourceID
        DurationReporter.shared.onTrackRestarted(track, sourceID: sourceID, isPlaying: isPlaying)
        Task { await DurationReporter.shared.reportRecentPlay(track, sourceID: sourceID) }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        guard let track = currentTrack, !scrobbled, progress > 1 else { return }
        scrobbled = true
        let sourceID = source.sourceID
        if completed {
            DurationReporter.shared.onTrackCompleted(track, sourceID: sourceID)
        }
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        beginPlaybackIntent()
        // Personal FM is a stream, not a fixed list — restart it in place.
        let preferred = startsWithCurrentOfficial
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context, preferCurrentOfficial: preferred)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await MusicAPI.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await MusicAPI.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await MusicAPI.dailyRecommendSongs(), .daily)
        case .cloud:
            let songs = try await MusicAPI.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            guard AccountStore.shared.isLoggedIn else { return nil }
            return (try await MusicAPI.recentSongs().map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await MusicAPI.playlistDetail(id: context.id)
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await MusicAPI.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    var playbackSession: PlaybackSession? {
        guard let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: savedRepeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress, styleSeed: styleRadio?.seed)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedAccountID
        try session.validateAccess(accountID: accountID)
        scrobbleIfNeeded(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(currentTrack ?? session.currentTrack, resumeAt: session.progress)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Preserve the Mac queue order independently of the mobile transition setting.
        finishCountedRepeat()
        playlistOrigin = nil
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.styleSeed != nil ? session.currentTrack.preferringActiveOfficial(false) : session.currentTrack
        playbackAccountID = session.accountID
        playNextList = session.playNext
        source = session.source
        repeatMode = !session.shuffled && session.repeatMode == RepeatMode.one.rawValue ? .one : .all
        fmPlayingInsertion = false
        styleRadio = session.styleSeed.map { SimilarStyleRadio(seed: $0) }
        if styleRadio != nil {
            activeQishuiScene = nil
            radioPlatform = .netease
            fmRejected = []
            fmRecent = []
        }
        isFMMode = styleRadio == nil && session.isFM
        finishStationRequest()
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
        scrobbled = true
    }

    func checkpointPlayback() { persistState() }

    func suspendForAccountChange() {
        Self.primary.resetAccountDeck()
        if Self.secondary == nil && FileManager.default.fileExists(atPath: KumonePaths.applicationSupport.appendingPathComponent("secondary-player-state.json").path) {
            _ = Self.secondPlayer()
        }
        Self.secondary?.resetAccountDeck()
    }

    private func resetAccountDeck() {
        resolveGeneration += 1
        scrobbled = true
        pause()
        stopFLAC()
        pendingAudioResourceLoader?.cancel()
        pendingAudioResourceLoader = nil
        engine.replaceCurrentItem(with: nil)
        releaseCurrentPlaybackResources()

        finishCountedRepeat()
        playlistOrigin = nil
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        currentTrack = nil
        playbackAccountID = nil
        source = .none
        isPlaying = false
        isBuffering = false
        duration = 0
        progress = 0
        servedQuality = nil
        playingOffline = false
        borrowedPlatform = nil
        customSourcePlatform = nil
        isTrial = false
        isFMMode = false
        styleRadio = nil
        activeQishuiScene = nil
        qishuiFeedState = nil
        fmUpcoming = []
        finishStationRequest()
        lyrics = nil
        lyricsCursor.activeIndex = nil
        showNowPlaying = false
        try? FileManager.default.removeItem(at: self.lastLyricsFileURL)
        self.systemSession?.clear()
        persistState()
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        // 落盘的一刻是不是在放，就是「被终止」和「主动暂停」的全部区别：
        // 暂停会立刻落盘一次（isPlaying 已经是 false），终止则停在最后一次
        // 定时落盘上（当时还在放）。冷启动的自动续播只看这一个 Bool。
        resumeFlag = isPlaying
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts, repeatPassesLeft: repeatPassesLeft)
        PlaybackStateStorage.save(state, to: self.stateFileURL)
    }

    /// 冷启动自动续播：接着上一次被终止时的曲目与进度播下去。
    ///
    /// 上一次是用户自己按的暂停时，`autoResumeSkipsUserPause` 打开就什么都不做
    /// ——曲目与进度照旧留在播放器里（底栏还是那首歌），只是不出声。
    /// 本次续播待用的缓存地址（只给下一次 resolveAndLoad 用一次）。
    private var pendingCachedStream: CachedStream?
    /// 当前正在用缓存地址播放；一旦失败就先清缓存再重新取链，而不是直接跳下一首。
    private var cachedStreamInUse = false

    func autoResumeOnLaunchIfNeeded() {
        let settings = SettingsManager.shared
        guard settings.autoResumeOnLaunch, let track = currentTrack else { return }
        guard resumeFlag || !settings.autoResumeSkipsUserPause else { return }
        // 续的是上次离开的位置，不是这一轮新听的内容，不记一次收听。
        scrobbled = progress > 0
        // 上一轮的地址还在就先用它起播；加载失败由 handleItemFailure 清缓存后重新取链。
        if let cached = self.loadCachedStream(), cached.trackID == track.id {
            pendingCachedStream = cached
        }
        startPlaying(track, resumeAt: progress)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: self.stateFileURL),
              let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let session = state.session {
            do {
                try session.validate()
                applyPlaybackSession(session)
                if let passes = state.repeatPassesLeft, passes > 0, !session.isFM, !session.shuffled {
                    repeatPassesLeft = passes
                    repeatMode = .one
                }
                self.systemSession?.updateMetadata(for: session.currentTrack, duration: duration)
                // 冷启动同步恢复上次那首的歌词缓存，底栏首帧即可显示歌词，同时后台刷新。
                restoreCachedLyricsSynchronously(for: session.currentTrack)
                Task {
                    await loadLyrics(for: session.currentTrack, generation: resolveGeneration)
                }
                Task {
                    await loadChorus(for: session.currentTrack, generation: resolveGeneration)
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        playlistOrigin = nil
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            self.systemSession?.updateMetadata(for: activeQueue[idx], duration: duration)
            restoreCachedLyricsSynchronously(for: activeQueue[idx])
            Task {
                await loadLyrics(for: activeQueue[idx], generation: resolveGeneration)
            }
            Task {
                await loadChorus(for: activeQueue[idx], generation: resolveGeneration)
            }
        }
    }

    private struct LastLyricsSnapshot: Codable {
        let trackID: Int
        let scope: String?
        let response: LyricResponse
    }

    private var lastLyricsFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent(second ? "secondary-last-lyrics.json" : "last-lyrics.json")
    }

    private func restoreCachedLyricsSynchronously(for track: Track) {
        guard let data = try? Data(contentsOf: self.lastLyricsFileURL),
              let snap = try? JSONDecoder().decode(LastLyricsSnapshot.self, from: data),
              snap.trackID == track.id
        else { return }
        if let savedScope = snap.scope, let currentScope = offlineAccountScope, savedScope != currentScope {
            return
        }
        applyLyrics(snap.response, for: track)
        updateLyricsCursor(at: progress)
    }

    private func saveLastLyricsSnapshot(trackID: Int, scope: String?, response: LyricResponse) {
        let snap = LastLyricsSnapshot(trackID: trackID, scope: scope, response: response)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: self.lastLyricsFileURL, options: .atomic)
        }
    }

    /// 上一首解析出来的播放地址：冷启动续播先用它直接起播，省掉一次取链。
    /// 与安卓端 `PlaybackService.lastPlayedUrl` 同一套思路（地址失效就回落取链）。
    private struct CachedStream: Codable {
        var trackID: Int
        var url: URL
        var timeMS: Int?
        var quality: String?
        var savedAt: Date
    }

    private var cachedStreamFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent(second ? "secondary-player-last-stream.json" : "player-last-stream.json")
    }

    private func loadCachedStream() -> CachedStream? {
        guard let data = try? Data(contentsOf: cachedStreamFileURL) else { return nil }
        return try? JSONDecoder().decode(CachedStream.self, from: data)
    }

    private func saveCachedStream(_ stream: CachedStream) {
        guard let data = try? JSONEncoder().encode(stream) else { return }
        try? data.write(to: cachedStreamFileURL, options: .atomic)
    }

    private func clearCachedStream() {
        try? FileManager.default.removeItem(at: cachedStreamFileURL)
    }

    private var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kumone", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent(second ? "secondary-player-state.json" : "player-state.json")
    }
}

#if os(iOS)
private extension PlayerService {
    @MainActor final class MixDeck {
        let candidate: PlaybackQueueCandidate
        let generation: Int
        let scope: String?
        let config: AutoMixConfiguration?
        let skipped: PlaybackQueueCandidate?
        let mode = PlaybackSources.shared.mode
        let preferred = SettingsManager.shared.audioQuality
        let preferLocal = SettingsManager.shared.preferLocal
        let player = AVPlayer()
        var flac: FLACFilePlayer?
        var flacFailed = false
        var isFLAC = false
        var flacPlatform: String?
        var flacTrackID: Int?
        var lease: OfflinePlaybackLease?
        var clip: CustomSourceAudioFiles.Clip?
        var quality: String?
        var borrowed: String?
        var url: URL?
        var audioTrack: AVAssetTrack?
        var sampleRate: Double?
        var preparedSpectrum: AudioSpectrum.PreparedMix?
        var plan: AutoMixTransitionPlan?
        var ready = false
        var isReadyNow: Bool {
            if let flac { return !flacFailed && flac.isReadyForPlayback }
            return player.currentItem?.status == .readyToPlay
        }
        var hasFailedNow: Bool {
            flacFailed || player.currentItem?.status == .failed
        }
        var isPlayingNow: Bool {
            flac?.isPlaying ?? (player.timeControlStatus == .playing)
        }
        var currentTimeSeconds: TimeInterval {
            flac?.position ?? player.currentTime().seconds
        }
        func setIncomingVolume(_ value: Float) {
            if let flac { flac.setVolume(value) }
            else { player.volume = value }
        }
        init(_ candidate: PlaybackQueueCandidate, _ generation: Int, _ scope: String?, _ config: AutoMixConfiguration?, skipped: PlaybackQueueCandidate? = nil) {
            self.skipped = skipped
            self.candidate = candidate
            self.generation = generation
            self.scope = scope
            self.config = config
            player.volume = 0
        }
    }

    var preloadCandidates: [PlaybackQueueCandidate] {
        guard !isSwitchingTrack, !isTrial, isRadioSession || !repeatsCurrentPass,
              sleepTimer.state != .endOfCurrentTrack else { return [] }
        return PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
            fm: fmUpcoming, isFM: isRadioSession, repeatAll: wrapsQueue, limit: 2)
    }

    func validMix(_ deck: MixDeck) -> Bool {
        if case .fm = deck.candidate.origin, let station = styleRadio, !station.eligible(deck.candidate.track) { return false }
        let candidates = preloadCandidates
        let matches = deck.skipped == nil ? candidates.first == deck.candidate
            : candidates.first == deck.skipped && candidates.dropFirst().first == deck.candidate
        return matches && incomingMix === deck && deck.generation == resolveGeneration && deck.scope == offlineAccountScope
            && deck.mode == PlaybackSources.shared.mode && deck.preferred == SettingsManager.shared.audioQuality
            && deck.preferLocal == SettingsManager.shared.preferLocal
            && deck.config == AutoMixConfiguration.user
    }

    private static let mixTeardownQueue = DispatchQueue(label: "com.antunes.mix.teardown", qos: .utility)

    func cancelMix() {
        guard let deck = incomingMix else { return }
        incomingMix = nil
        mixPreparation?.cancel(); mixPreparation = nil
        if mixAutomation != nil {
            mixAutomation?.cancel(); mixAutomation = nil
            if engine.rate != 0 { engine.rate = 1 }
            applyOutputVolume(volume)
        }
        let playerToTearDown = deck.player
        playerToTearDown.volume = 0
        playerToTearDown.cancelPendingPrerolls()
        playerToTearDown.pause()
        // 挂有 MTAudioProcessingTap 时在主线程同步 replaceCurrentItem(with: nil) 可能等待音频渲染线程退出而卡死主线程。
        Self.mixTeardownQueue.async {
            playerToTearDown.replaceCurrentItem(with: nil)
        }
        deck.flac?.stop()
        deck.flac = nil
        if let lease = deck.lease {
            deck.lease = nil
            Task { try? await OfflineStore.shared.release(lease) }
        }
    }

    func checkMix(remaining: Double, preparingOnly: Bool = false) {
        guard remaining > 0, remaining <= AutoMixConfiguration.preloadLeadTime else { return }
        if let deck = incomingMix {
            guard validMix(deck) else { cancelMix(); return }
            if deck.hasFailedNow {
                cancelMix(); mixRetryAfter = Date().addingTimeInterval(10); return
            }
            guard !preparingOnly, isPlaying, !isScrubbing, deck.ready, mixAutomation == nil, let plan = deck.plan,
                  livePlaybackTime >= plan.outgoingStartTime, remaining > 0.15,
                  deck.isReadyNow else { return }
            fadeTask?.cancel()
            mixAutomation = Task { [weak self] in await self?.runMix(deck, plan) }
            return
        }
        guard duration > 0, Date() >= mixRetryAfter,
              let candidate = preloadCandidates.first else { return }
        let deck = MixDeck(candidate, resolveGeneration, offlineAccountScope, AutoMixConfiguration.user)
        incomingMix = deck
        mixPreparation = Task { [weak self] in await self?.prepareMix(deck) }
    }

    func mixURL(_ deck: MixDeck) async -> URL? {
        let track = deck.candidate.track
        var local: OfflinePlaybackLease?
        if deck.preferLocal {
            local = await LocalCopyFinder.lease(for: track, quality: nil, accountScope: deck.scope)
        }
        if local == nil {
            local = await acquireOfflineLease(for: track, generation: deck.generation,
                                              preferredQuality: deck.preferred, anyQuality: usesOfflineQueue || deck.preferLocal)
        }
        if let lease = local {
            guard validMix(deck) else { try? await OfflineStore.shared.release(lease); return nil }
            deck.lease = lease
            deck.quality = lease.localQuality
            deck.isFLAC = lease.descriptor.identity.format == .flac
            return lease.url
        }
        guard validMix(deck), !usesOfflineQueue else { return nil }
        ExtraPlatformRouter.shared.restore(track)
        let mode = deck.mode, origin = trackSourcePlatform(track)
        let active = activeOfficialPlatform(for: track, mode: mode)
        let provider = active ?? origin.platform
        let cross = active.map { $0.source != origin } ?? false
        let match = cross && mode.allowsOfficial ? (try? await matchActiveOfficial(track, platform: provider)) : track
        let tiers: [AudioQuality?] = mode == .qualityPriority ? AudioQuality.descendingTiers(from: deck.preferred).map { Optional($0) } : [nil]
        for tier in tiers {
            guard validMix(deck) else { return nil }
            if mode.allowsOfficial, let official = await resolveOfficialPlayback(for: track,
                officialTrack: match, provider: provider, crossOfficial: cross, preferred: deck.preferred,
                strictTier: tier, activeOfficial: active, generation: deck.generation), !official.isTrial {
                deck.quality = official.servedQuality
                deck.isFLAC = official.isFLAC
                deck.flacPlatform = official.platform.scopePrefix
                deck.flacTrackID = official.resolvedTrackID
                if cross { deck.borrowed = official.platform.displayTag }
                return official.url
            }
            guard validMix(deck), !track.isCloud else { return nil }
            if mode.allowsAccounts {
                let excluded = mode.allowsOfficial && active == nil ? origin : AccountStore.shared.activePlatform.source
                let accounts = await PlaybackSources.shared.rankedAccounts(excluding: excluded)
                for account in accounts where mode != .accounts || account.isMember == true {
                    guard validMix(deck) else { return nil }
                    if let found = try? await resolveSavedSource(account, track: track,
                        query: track.name + " " + track.artistNames, preferred: tier ?? deck.preferred, exactTier: tier),
                        (AudioQuality(rawValue: found.quality)?.qualityRank ?? -1) >= (tier?.qualityRank ?? -1) {
                        deck.borrowed = account.platform.displayTag
                        deck.quality = found.quality
                        deck.isFLAC = found.url.pathExtension.lowercased() == "flac" || Self.isLosslessQuality(found.quality)
                        deck.flacPlatform = account.platform.scopePrefix
                        return found.url
                    }
                }
            }
            if validMix(deck), mode.allowsCustom, let clip = try? await CustomSourceResolver.sharedAudio(
                track: track, quality: tier ?? deck.preferred, accountScope: deck.scope ?? AccountStore.guestScope),
                (AudioQuality(rawValue: clip.descriptor.identity.quality)?.qualityRank ?? -1) >= (tier?.qualityRank ?? -1) {
                deck.clip = clip
                deck.borrowed = clip.script
                deck.quality = clip.descriptor.identity.quality
                deck.isFLAC = clip.descriptor.identity.format == .flac
                return clip.url
            }
        }
        return nil
    }

    func prepareMix(_ deck: MixDeck) async {
        defer {
            if incomingMix === deck && !deck.ready {
                cancelMix(); mixRetryAfter = Date().addingTimeInterval(12)
            }
        }
        let resolved = await mixURL(deck)
        guard !Task.isCancelled, validMix(deck), let current = currentTrack else { return }
        guard let url = resolved else {
            guard deck.skipped == nil, let second = preloadCandidates.dropFirst().first,
                  second.track.id != current.id else { return }
            let fallback = MixDeck(second, deck.generation, deck.scope, deck.config, skipped: deck.candidate)
            incomingMix = fallback
            await prepareMix(fallback)
            return
        }
        let track = deck.candidate.track
        var analysisTarget = url
        let length: Double
        if deck.isFLAC {
            let flac = FLACFilePlayer()
            flac.attachesFlowOnLoad = false
            flac.setVolume(0)
            flac.onError = { [weak deck] _ in deck?.flacFailed = true }
            deck.flac = flac
            if url.isFileURL {
                deck.url = url
                do {
                    try flac.load(url: url, startAt: 0, autoplay: false)
                } catch {
                    deck.flacFailed = true
                    return
                }
            } else {
                let remote = CDNHost.preferred(for: url)
                let platform = deck.flacPlatform ?? trackSourcePlatform(track).scopePrefix
                let quality = deck.quality ?? deck.preferred.rawValue
                let cacheURL = FLACFileStore.cacheURL(platform: platform, trackID: deck.flacTrackID ?? track.id, quality: quality)
                deck.url = FileManager.default.fileExists(atPath: cacheURL.path) ? cacheURL : remote
                analysisTarget = deck.url ?? remote
                flac.loadStream(remoteURL: remote, cacheURL: cacheURL, startAt: 0, autoplay: false)
            }
            for _ in 0..<200 {
                guard validMix(deck), !deck.flacFailed else { return }
                if flac.isReadyForPlayback { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard validMix(deck), !deck.flacFailed, flac.isReadyForPlayback else { return }
            length = flac.duration > 0 ? flac.duration : track.duration
            deck.ready = true
        } else {
            deck.url = url
            let asset = AVURLAsset(url: url)
            // 先解析音轨再挂载 audioMix，最后再 replaceCurrentItem，与正常播放路径一致，避免在活跃 item 上修改 audioMix 引起管线卡死。
            (deck.audioTrack, deck.sampleRate) = await loadAudioTrack(from: asset, timeout: 2)
            guard validMix(deck) else { return }
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = max(20, (deck.config?.fixedDuration ?? 0) + 5)
            item.audioTimePitchAlgorithm = .timeDomain
            if let audio = deck.audioTrack,
               let prepared = AudioSpectrum.shared.prepareAudioMix(for: audio) {
                item.audioMix = prepared.audioMix
                deck.preparedSpectrum = prepared
            }
            deck.player.replaceCurrentItem(with: item)
            for _ in 0..<200 {
                guard validMix(deck), item.status != .failed else { return }
                if item.status == .readyToPlay { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard validMix(deck), item.status == .readyToPlay else { return }
            length = item.duration.seconds.isFinite ? item.duration.seconds : track.duration
            deck.ready = true
            deck.player.preroll(atRate: 1) { _ in }
        }
        // Preload is independent of mixing. No plan means natural-end handoff only.
        guard let config = deck.config else { return }
        deck.plan = AutoMixTransitionPlanner.makePlan(configuration: config, outgoingDuration: duration,
            incomingDuration: length, analysis: nil)
        guard config.mode == .smart, let outgoing = mixAnalysisURL,
              config.analyzesStreamingTracks || (outgoing.isFileURL && analysisTarget.isFileURL),
              duration.isFinite, length.isFinite, length > 1 else { return }
        if mixAnalyzer == nil || mixAnalyzerScope != deck.scope {
            mixAnalyzerScope = deck.scope
            mixAnalyzer = try? AutoMixAudioAnalyzer()
        }
        guard let analyzer = mixAnalyzer,
              let result = try? await analyzer.analyzePair(
                outgoing: .init(songID: current.id, source: .init(url: outgoing), duration: duration, isDownloaded: outgoing.isFileURL),
                incoming: .init(songID: track.id, source: .init(url: analysisTarget), duration: length, isDownloaded: analysisTarget.isFileURL)),
              validMix(deck), mixAutomation == nil else { return }
        if let station = styleRadio {
            for (id, sample) in [(current.id, result.outgoing), (track.id, result.incoming)] {
                let values = sample.normalizedEnergy
                let energy = values.isEmpty ? 0 : Double(values.reduce(0, +)) / Double(values.count)
                station.observeAudio(id: id, bpm: sample.confidence >= 0.42 ? sample.bpm : 0, energy: energy)
            }
            if case .fm = deck.candidate.origin, !station.eligible(track) {
                cancelMix()
                fmUpcoming.removeAll { $0.id == track.id }
                prepareStyleBatch()
                return
            }
        }
        guard let plan = AutoMixTransitionPlanner.makePlan(configuration: config, outgoingDuration: duration,
                incomingDuration: length, analysis: result), plan.outgoingStartTime > livePlaybackTime + 1 else { return }
        if plan.incomingStartTime > 0 {
            deck.ready = false
            if let flac = deck.flac {
                flac.seek(to: plan.incomingStartTime)
                for _ in 0..<40 {
                    guard validMix(deck), !deck.flacFailed else { return }
                    if flac.isReadyForPlayback { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard validMix(deck), !deck.flacFailed, flac.isReadyForPlayback else { return }
                deck.ready = true
            } else {
                deck.player.cancelPendingPrerolls()
                guard await deck.player.seek(to: CMTime(seconds: plan.incomingStartTime, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero), validMix(deck) else { return }
                deck.ready = true
                deck.player.preroll(atRate: 1) { _ in }
            }
        }
        deck.plan = plan
    }

    func runMix(_ deck: MixDeck, _ plan: AutoMixTransitionPlan) async {
        guard validMix(deck) else { return }
        if let incomingFLAC = deck.flac {
            incomingFLAC.play()
        } else {
            deck.player.cancelPendingPrerolls()
            deck.player.playImmediately(atRate: Float(plan.incomingStartPlaybackRate))
        }
        var waits = 0
        while !Task.isCancelled && incomingMix === deck {
            guard isPlaying, !isScrubbing, validMix(deck), !deck.hasFailedNow else { cancelMix(); return }
            if deck.isPlayingNow && (flacPlayer != nil || engine.timeControlStatus == .playing) {
                waits = 0
                let endRate = (flacPlayer == nil && deck.flac == nil) ? plan.outgoingEndPlaybackRate : 1
                let p = AutoMixTempoEnvelope.progress(forContentDuration: livePlaybackTime - plan.outgoingStartTime,
                    wallClockDuration: plan.duration, startRate: 1, endRate: endRate)
                let gain = AutoMixFadeEnvelope.gains(at: p, curve: plan.fadeCurve)
                applyOutputVolume(volume * gain.outgoing)
                deck.setIncomingVolume(volume * gain.incoming)
                if flacPlayer == nil && deck.flac == nil {
                    let targetRate = AutoMixTempoEnvelope.playbackRate(at: p, startRate: 1, endRate: endRate)
                    if abs(engine.rate - targetRate) > 0.002 { engine.rate = targetRate }
                } else if flacPlayer == nil && abs(engine.rate - 1) > 0.002 {
                    engine.rate = 1
                }
                if deck.flac == nil {
                    let targetRate = AutoMixTempoEnvelope.playbackRate(at: p, startRate: plan.incomingStartPlaybackRate, endRate: 1)
                    if abs(deck.player.rate - targetRate) > 0.002 { deck.player.rate = targetRate }
                }
                if p >= 0.999 {
                    applyOutputVolume(0)
                    deck.setIncomingVolume(volume)
                    if deck.flac == nil && abs(deck.player.rate - 1) > 0.001 { deck.player.rate = 1 }
                    if !promoteMix(deck) { cancelMix() }
                    return
                }
            } else {
                waits += 1
                if waits > 16 { cancelMix(); return }
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    func promoteMix(_ deck: MixDeck) -> Bool {
        guard isPlaying, !isScrubbing, validMix(deck), deck.ready, deck.isReadyNow else { return false }
        incomingMix = nil
        mixPreparation?.cancel(); mixPreparation = nil
        mixAutomation?.cancel(); mixAutomation = nil
        cancelStallCheck()
        scrobbleIfNeeded(completed: true)
        // A skipped insertion belongs to the consumed prefix, not the next transition.
        if let skipped = deck.skipped, case .inserted = skipped.origin,
           case .queue = deck.candidate.origin { playNextList.removeFirst() }
        switch deck.candidate.origin {
        case .inserted(let n): playNextList.removeFirst(n + 1); fmPlayingInsertion = isRadioSession
        case .queue(let n): currentIndex = n
        case .fm(let n):
            fmPlayingInsertion = false
            if let skipped = deck.skipped, case .inserted = skipped.origin { playNextList.removeFirst() }
            fmRecent.append(fmUpcoming[n].id)
            fmUpcoming.removeFirst(n + 1)
            if fmRecent.count > 64 { fmRecent.removeFirst() }
        }
        pendingAutoAdvance = true
        promotedMix = deck
        let elapsed = deck.currentTimeSeconds
        startPlaying(deck.candidate.track, resumeAt: elapsed.isFinite ? elapsed : 0)
        return true
    }

    func installMix(_ deck: MixDeck, track: Track, generation: Int) {
        let outgoingEngine = engine
        let outgoingFLAC = flacPlayer
        flacTimer?.cancel()
        flacTimer = nil
        flacPlayer = nil
        let outgoingCustomFile = customPlaybackFile
        customPlaybackFile = nil
        let outgoingResourceLoader = audioResourceLoader
        audioResourceLoader = nil
        let outgoingCacheLease = audioCacheLease
        audioCacheLease = nil
        let outgoingOfflineLease = offlinePlaybackLease
        offlinePlaybackLease = nil

        outgoingEngine.volume = 0
        outgoingFLAC?.setVolume(0)
        stopObservingItem()

        offlinePlaybackLease = deck.lease
        customPlaybackFile = deck.clip
        playingOffline = deck.lease != nil
        playingAlternateSource = deck.borrowed != nil
        servedQuality = deck.quality
        borrowedPlatform = deck.borrowed
        customSourcePlatform = deck.clip?.platform
        mixAnalysisURL = deck.url
        if deck.lease == nil, let promotedURL = deck.url {
            let inferredFormat: OfflineAudioFormat? = deck.isFLAC ? .flac
                : OfflineAudioFormat(rawValue: promotedURL.pathExtension.lowercased())
            playbackStream = PlaybackStream(
                trackID: track.id,
                url: promotedURL,
                quality: deck.quality,
                platform: track.platformSong?.source.platform,
                localFileURL: promotedURL.isFileURL ? promotedURL : nil,
                format: inferredFormat,
                isCustomSource: deck.clip != nil
            )
        } else {
            playbackStream = nil
        }

        let outgoingTimeObserver = timeObserver
        timeObserver = nil
        if let incomingFLAC = deck.flac {
            deck.flac = nil
            engine = AVPlayer()
            attachPlaybackClock()
            incomingFLAC.onEnded = { [weak self] in self?.handleItemEnded() }
            incomingFLAC.onReadyToPlay = { [weak self] in
                guard let self, self.resolveGeneration == generation else { return }
                self.consecutiveFailures = 0
                self.markAudible(generation: generation)
                self.endBackgroundTransitionTask()
                self.systemSession?.updateElapsed(self.livePlaybackTime, rate: self.isPlaying ? 1 : 0)
            }
            incomingFLAC.onDuration = { [weak self] dur in
                guard let self, self.resolveGeneration == generation, dur > 0 else { return }
                self.duration = dur
                self.systemSession?.updateMetadata(for: track, duration: dur)
            }
            incomingFLAC.onError = { [weak self] error in
                guard let self, self.resolveGeneration == generation else { return }
                Self.resolveLog.warning("Promoted FLAC failed: \(error.localizedDescription, privacy: .public)")
                guard self.isPlaying else { self.stopFLAC(); self.endBackgroundTransitionTask(); return }
                let resumeAt = self.livePlaybackTime
                self.rearmResolveWatchdogAfterFailure(track: track, generation: generation)
                self.beginBackgroundTransitionTask()
                self.stopFLAC()
                if ConnectivityFailure.matches(error), self.itemRetryGeneration != generation {
                    self.itemRetryGeneration = generation
                    Task { await self.resolveAndLoad(track, generation: generation, skipsLocalCopies: true, resumeAt: resumeAt) }
                    return
                }
                if PlaybackSources.shared.mode.isAutomatic {
                    Task {
                        if await self.loadAlternateSource(for: track, generation: generation, resumeAt: resumeAt) { return }
                        if self.resolveGeneration == generation { self.handleUnplayable(track) }
                    }
                } else {
                    self.handleUnplayable(track)
                }
            }
            flacPlayer = incomingFLAC
            bindPlayingFormat(incomingFLAC)
            matchCurrentUSBRate()
            incomingFLAC.attachSpectrumFlow()
            incomingFLAC.setVolume(volume)
            if !incomingFLAC.isPlaying { incomingFLAC.play() }
            if incomingFLAC.duration > 0 {
                duration = incomingFLAC.duration
                self.systemSession?.updateMetadata(for: track, duration: incomingFLAC.duration)
            }
            startFLACTimer()
        } else {
            deck.player.cancelPendingPrerolls()
            engine = deck.player
            itemSampleRate = deck.sampleRate
            matchCurrentUSBRate()
            attachPlaybackClock()
            if let prepared = deck.preparedSpectrum {
                AudioSpectrum.shared.activatePreparedMix(prepared)
            } else if let item = engine.currentItem, let audio = deck.audioTrack {
                item.audioMix = AudioSpectrum.shared.makeAudioMix(for: audio)
            } else {
                AudioSpectrum.shared.markUntappable()
            }
            if let item = engine.currentItem {
                observeItem(item, track: track, generation: generation, remoteURL: deck.url?.isFileURL == false ? deck.url : nil, durationMS: nil)
            }
            let targetVol: Float = isDLNAMuted ? 0 : volume
            if abs(engine.volume - targetVol) > 0.001 { engine.volume = targetVol }
            if engine.timeControlStatus != .playing {
                engine.playImmediately(atRate: 1)
            } else if abs(engine.rate - 1) > 0.001 {
                engine.rate = 1
            }
        }
        isBuffering = false
        itemStarted(generation: generation)
        scrobbleStartIfNeeded()

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            if let outgoingTimeObserver { outgoingEngine.removeTimeObserver(outgoingTimeObserver) }
            outgoingEngine.volume = 0
            outgoingEngine.pause()
            Self.mixTeardownQueue.async {
                outgoingEngine.replaceCurrentItem(with: nil)
            }
            outgoingFLAC?.stop()
            outgoingResourceLoader?.cancel()
            if let outgoingCacheLease { self?.releaseAudioCacheLease(outgoingCacheLease) }
            if let outgoingOfflineLease { try? await OfflineStore.shared.release(outgoingOfflineLease) }
            _ = outgoingCustomFile
        }
    }
}
#else
private extension PlayerService { func cancelMix() {} }
#endif
#endif
