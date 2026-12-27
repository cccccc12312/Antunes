import AVFoundation
#if os(iOS)
import Combine
#endif
import Foundation

/// 帧精确的 FLAC 播放器，同时支持：
/// 1. 本地缓存/离线文件：`AVAudioFile + scheduleSegment(startingFrame:)`，0 采样误差；
/// 2. 远端流式边下边播：`FLACStreamSession`（`AudioFileStream + C AudioConverter`）→ `AVAudioPlayerNode`，
///    首包到达即起播，同步写盘转正缓存；
/// 3. 流式期间跳转：基于 `FLACParser` 读取目标帧精确采样号并按采样裁剪/锚定 `startedAtFrame`，
///    保证声音、进度条与歌词严格对齐。
@MainActor
final class FLACFilePlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    #if os(iOS)
    private let eqNode = AVAudioUnitEQ(numberOfBands: EqualizerConfiguration.bandCount)
    private var eqCancellables: Set<AnyCancellable> = []
    private var engineConfigObserver: NSObjectProtocol?
    #endif
    private var file: AVAudioFile?
    private var streamSession: FLACStreamSession?
    private var completedLocalURL: URL?

    private var scheduleToken = UUID()
    private var startedAtFrame: AVAudioFramePosition = 0
    private var sampleRate: Double = 0
    #if os(iOS)
    var sourceSampleRate: Double { sampleRate }
    var onPlayingFormat: ((Double) -> Void)?
    #endif
    private var streamDuration: TimeInterval = 0
    private var pausedPosition: TimeInterval = 0
    private var volume: Float = 1

    private var hasScheduledSegment = false
    private var queuedStreamBuffers = 0
    private var streamFinishedDecoding = false
    private var hasStartedStreamNode = false

    var onEnded: (@MainActor () -> Void)?
    var onDuration: (@MainActor (TimeInterval) -> Void)?
    var onReadyToPlay: (@MainActor () -> Void)?
    var onError: (@MainActor (Error) -> Void)?

    /// Preload decks defer attaching the global spectrum flow tap until promoted
    /// so the currently audible song keeps driving the fluid artwork without interruption.
    var attachesFlowOnLoad = true

    private(set) var isLoaded = false
    private(set) var isPlaying = false

    var isReadyForPlayback: Bool {
        isLoaded && (file != nil || (sampleRate > 0 && queuedStreamBuffers > 0))
    }

    var duration: TimeInterval {
        if let file, sampleRate > 0 {
            return Double(file.length) / sampleRate
        }
        return streamDuration
    }

    init() {
        engine.attach(node)
        #if os(iOS)
        engine.attach(eqNode)
        configureEqualizerBands()
        applySoundEffects()
        let settings = SettingsManager.shared
        settings.$soundEffectPreset
            .dropFirst()
            .sink { [weak self] _ in self?.applySoundEffects() }
            .store(in: &eqCancellables)
        settings.$customEqualizerGains
            .dropFirst()
            .sink { [weak self] _ in self?.applySoundEffects() }
            .store(in: &eqCancellables)
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleEngineConfigurationChange()
            }
        }
        #endif
    }

    deinit {
        #if os(iOS)
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
        }
        #endif
    }

    #if os(iOS)
    /// 音频会话激活、采样率切换（如 44.1kHz ↔ 48/96kHz 自定义 FLAC）或输出路由变化时，
    /// 系统会暂停 AVAudioEngine；若仍在播放态则自动重启引擎并恢复音量，避免进度走但无声。
    private func handleEngineConfigurationChange() {
        guard isLoaded, isPlaying else { return }
        engine.mainMixerNode.outputVolume = volume
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
        if file != nil {
            if !node.isPlaying {
                if !hasScheduledSegment { scheduleFile(at: pausedPosition) }
                node.play()
            }
        } else if sampleRate > 0, queuedStreamBuffers > 0, !node.isPlaying {
            node.play()
            hasStartedStreamNode = true
        }
    }
    #endif

    #if os(iOS)
    private func configureEqualizerBands() {
        // AVAudioUnitEQ 带宽单位为倍频程（octave），按 Q = 1.4 换算与 AVPlayer 端保持一致。
        let bandwidth = Float(2.0 / log(2.0) * asinh(1.0 / (2.0 * EqualizerMath.q)))
        for (index, band) in eqNode.bands.enumerated() where EqualizerConfiguration.frequencies.indices.contains(index) {
            band.filterType = .parametric
            band.frequency = EqualizerConfiguration.frequencies[index]
            band.bandwidth = bandwidth
            band.gain = 0
            band.bypass = false
        }
    }

    private func applySoundEffects() {
        let settings = SettingsManager.shared
        let params = SoundEffectParameters(
            preset: settings.soundEffectPreset,
            custom: settings.customEqualizerConfiguration
        )
        eqNode.bypass = params.isBypassed
        eqNode.globalGain = params.preampDB
        for (index, band) in eqNode.bands.enumerated() where params.gains.indices.contains(index) {
            band.gain = params.gains[index]
        }
    }
    #endif

    // MARK: - Loading (Local File)

    func load(url: URL, startAt: TimeInterval = 0, autoplay: Bool) throws {
        stop()
        let file = try AVAudioFile(forReading: url)
        self.file = file
        self.completedLocalURL = url
        let format = file.processingFormat
        sampleRate = format.sampleRate
        #if os(iOS)
        if autoplay { onPlayingFormat?(sampleRate) }
        engine.connect(node, to: eqNode, format: format)
        engine.connect(eqNode, to: engine.mainMixerNode, format: format)
        if attachesFlowOnLoad { AudioSpectrum.shared.attachFlow(to: eqNode) }
        #else
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #endif
        engine.mainMixerNode.outputVolume = volume
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        isLoaded = true
        scheduleFile(at: startAt)
        if autoplay { play() } else { pausedPosition = startAt }
    }

    // MARK: - Loading (Streaming + Disk Cache)

    func loadStream(remoteURL: URL, cacheURL: URL, startAt: TimeInterval = 0, autoplay: Bool) {
        if FileManager.default.fileExists(atPath: cacheURL.path),
           let size = (try? cacheURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           size > 65_536 {
            do {
                try load(url: cacheURL, startAt: startAt, autoplay: autoplay)
                return
            } catch {
                try? FileManager.default.removeItem(at: cacheURL)
            }
        }

        stop()
        isPlaying = autoplay
        pausedPosition = max(0, startAt)
        isLoaded = true

        let session = FLACStreamSession(remoteURL: remoteURL, cacheURL: cacheURL, initialSeekSeconds: startAt)
        self.streamSession = session

        // 使用 DispatchQueue.main.async 保证来自 workQueue 的回调严格按 FIFO 顺序到达主线程，
        // 避免两个独立 Task { @MainActor in } 乱序导致 onDecodingFinished 抢跑在尾包 onBuffer 之前。
        session.onFormat = { [weak self, weak session] format, totalDuration, anchorFrame in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session else { return }
                    self.configureStreamGraph(format: format, totalDuration: totalDuration, anchorFrame: anchorFrame)
                }
            }
        }
        session.onSeekAnchor = { [weak self, weak session] anchorFrame in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session else { return }
                    self.resetStreamNode(anchorFrame: anchorFrame, pausedAt: self.sampleRate > 0 ? Double(anchorFrame) / self.sampleRate : 0)
                }
            }
        }
        session.onBuffer = { [weak self, weak session] buffer, token in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session else { return }
                    self.enqueueStreamBuffer(buffer, sessionToken: token)
                }
            }
        }
        session.onDecodingFinished = { [weak self, weak session] token in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session, token == session.activeToken else { return }
                    self.streamFinishedDecoding = true
                    if self.queuedStreamBuffers == 0 {
                        self.finishStreamPlayback()
                    }
                }
            }
        }
        session.onCacheCommitted = { [weak self, weak session] localURL in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session else { return }
                    self.completedLocalURL = localURL
                }
            }
        }
        session.onError = { [weak self, weak session] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.streamSession === session else { return }
                    self.isPlaying = false
                    self.onError?(error)
                }
            }
        }

        session.start()
    }

    // MARK: - Transport

    func play() {
        guard isLoaded else { return }
        isPlaying = true
        if file != nil {
            engine.mainMixerNode.outputVolume = volume
            if !engine.isRunning {
                engine.prepare()
                try? engine.start()
            }
            if !node.isPlaying {
                if !hasScheduledSegment {
                    scheduleFile(at: pausedPosition)
                }
                node.play()
                onReadyToPlay?()
            }
            return
        }
        if sampleRate > 0 {
            engine.mainMixerNode.outputVolume = volume
            if !engine.isRunning {
                engine.prepare()
                try? engine.start()
            }
            if queuedStreamBuffers > 0 && !node.isPlaying {
                node.play()
                hasStartedStreamNode = true
                onReadyToPlay?()
            }
        }
    }

    func pause() {
        guard isLoaded else { return }
        pausedPosition = position
        if node.isPlaying { node.pause() }
        if engine.isRunning { engine.pause() }
        isPlaying = false
    }

    func seek(to time: TimeInterval) {
        guard isLoaded else { return }
        let dur = duration
        let clamped = dur > 0 ? max(0, min(time, max(dur - 0.05, 0))) : max(0, time)

        if file != nil {
            scheduleFile(at: clamped)
            if isPlaying {
                if !engine.isRunning { try? engine.start() }
                node.play()
            } else {
                pausedPosition = clamped
            }
            return
        }
        if let completedLocalURL,
           FileManager.default.fileExists(atPath: completedLocalURL.path) {
            let resumePlaying = isPlaying
            do {
                try load(url: completedLocalURL, startAt: clamped, autoplay: resumePlaying)
                return
            } catch {
                // 失败则继续走流式 seek
            }
        }

        let estimatedFrame = sampleRate > 0 ? AVAudioFramePosition(clamped * sampleRate) : 0
        resetStreamNode(anchorFrame: estimatedFrame, pausedAt: clamped)
        streamSession?.seek(to: clamped)
    }

    func stop() {
        #if os(iOS)
        AudioSpectrum.shared.detachFlow(from: eqNode)
        #endif
        scheduleToken = UUID()
        streamSession?.cancel()
        streamSession = nil
        node.stop()
        node.reset()
        engine.stop()
        isLoaded = false
        isPlaying = false
        hasScheduledSegment = false
        hasStartedStreamNode = false
        file = nil
        completedLocalURL = nil
        sampleRate = 0
        streamDuration = 0
        startedAtFrame = 0
        pausedPosition = 0
        queuedStreamBuffers = 0
        streamFinishedDecoding = false
    }

    func setVolume(_ value: Float) {
        volume = value
        engine.mainMixerNode.outputVolume = value
    }

    #if os(iOS)
    func attachSpectrumFlow() {
        attachesFlowOnLoad = true
        if isLoaded && (file != nil || sampleRate > 0) {
            AudioSpectrum.shared.attachFlow(to: eqNode)
        }
    }
    #endif

    /// 硬件实际已渲染采样对应的原始秒数（未裁剪）。
    private var rawRenderedPosition: TimeInterval? {
        guard isLoaded, sampleRate > 0,
              node.isPlaying, let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime) else {
            return nil
        }
        let frames = AVAudioFramePosition(playerTime.sampleTime)
        return Double(startedAtFrame + max(0, frames)) / sampleRate
    }

    /// 精确播放位置：由已渲染给音频硬件的真实采样帧数计算，严格夹在 `[0, duration]` 内。
    var position: TimeInterval {
        guard let raw = rawRenderedPosition else { return pausedPosition }
        let dur = duration
        return dur > 0 ? min(raw, dur) : raw
    }

    /// 后台兜底看门狗：若系统路由变化等极端情况吞掉了底层 completion 回调，
    /// 一旦硬件渲染时钟达到总时长且缓冲已播尽，主动收尾触发切歌，绝不卡死或越界。
    func pollCompletionIfNeeded() {
        guard isPlaying, let raw = rawRenderedPosition else { return }
        let dur = duration
        guard dur > 0 else { return }
        if file != nil, raw >= dur + 0.15 {
            hasScheduledSegment = false
            isPlaying = false
            node.stop()
            pausedPosition = dur
            onEnded?()
        } else if file == nil, streamFinishedDecoding, queuedStreamBuffers == 0 || raw >= dur + 0.25 {
            finishStreamPlayback()
        }
    }

    // MARK: - Private (Local File)

    private func scheduleFile(at time: TimeInterval) {
        guard let file else { return }
        let startFrame = AVAudioFramePosition(max(0, time) * sampleRate)
        guard startFrame < file.length else { return }
        let remaining = AVAudioFrameCount(file.length - startFrame)
        let token = UUID()
        scheduleToken = token
        startedAtFrame = startFrame
        pausedPosition = time
        // 无论 node 当前是否在播，都必须调用 node.stop() 清空此前排队的所有片段，
        // 避免重复排队导致同一首歌连播两遍且 sampleTime 越过总时长。
        node.stop()
        hasScheduledSegment = true
        node.scheduleSegment(file, startingFrame: startFrame, frameCount: remaining, at: nil) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.scheduleToken == token else { return }
                    self.hasScheduledSegment = false
                    self.isPlaying = false
                    if self.node.isPlaying { self.node.stop() }
                    self.pausedPosition = self.duration
                    self.onEnded?()
                }
            }
        }
    }

    // MARK: - Private (Streaming)

    private func configureStreamGraph(format: AVAudioFormat, totalDuration: TimeInterval, anchorFrame: AVAudioFramePosition) {
        sampleRate = format.sampleRate
        if totalDuration > 0 {
            streamDuration = totalDuration
            onDuration?(totalDuration)
        }
        resetStreamNode(anchorFrame: anchorFrame, pausedAt: sampleRate > 0 ? Double(anchorFrame) / sampleRate : 0)

        if engine.isRunning { engine.stop() }
        #if os(iOS)
        if isPlaying { onPlayingFormat?(sampleRate) }
        engine.connect(node, to: eqNode, format: format)
        engine.connect(eqNode, to: engine.mainMixerNode, format: format)
        if attachesFlowOnLoad { AudioSpectrum.shared.attachFlow(to: eqNode) }
        #else
        engine.connect(node, to: engine.mainMixerNode, format: format)
        #endif
        engine.mainMixerNode.outputVolume = volume
        engine.prepare()
        do {
            try engine.start()
        } catch {
            onError?(error)
        }
    }

    private func resetStreamNode(anchorFrame: AVAudioFramePosition, pausedAt: TimeInterval) {
        scheduleToken = UUID()
        node.stop()
        node.reset()
        startedAtFrame = anchorFrame
        pausedPosition = pausedAt
        hasScheduledSegment = false
        queuedStreamBuffers = 0
        streamFinishedDecoding = false
        hasStartedStreamNode = false
    }

    private func enqueueStreamBuffer(_ buffer: AVAudioPCMBuffer, sessionToken: Int) {
        guard let session = streamSession, sessionToken == session.activeToken else { return }
        let localToken = scheduleToken
        queuedStreamBuffers += 1
        if queuedStreamBuffers >= 12 {
            session.setDecodingSuspended(true)
        }
        node.scheduleBuffer(buffer) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.scheduleToken == localToken else { return }
                    self.queuedStreamBuffers = max(0, self.queuedStreamBuffers - 1)
                    if self.queuedStreamBuffers < 6 {
                        self.streamSession?.setDecodingSuspended(false)
                    }
                    if self.streamFinishedDecoding && self.queuedStreamBuffers == 0 {
                        self.finishStreamPlayback()
                    }
                }
            }
        }
        if isPlaying && !hasStartedStreamNode {
            if !engine.isRunning { try? engine.start() }
            node.play()
            hasStartedStreamNode = true
            onReadyToPlay?()
        }
    }

    private func finishStreamPlayback() {
        scheduleToken = UUID()
        isPlaying = false
        hasStartedStreamNode = false
        queuedStreamBuffers = 0
        if node.isPlaying { node.stop() }
        if duration > 0 { pausedPosition = duration }
        onEnded?()
    }
}
