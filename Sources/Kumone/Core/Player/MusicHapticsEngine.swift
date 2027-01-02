#if os(iOS)
import Combine
import CoreHaptics
import Foundation
import UIKit

/// 音乐触感内容模式：全部（人声+节奏）/ 仅节奏 / 仅人声。
enum MusicHapticsMode: String, CaseIterable, Identifiable, Sendable {
    case full
    case rhythm
    case vocals

    var id: String { rawValue }
    var title: String {
        switch self {
        case .full: return String(localized: "人声与节奏", bundle: AppLanguage.bundle)
        case .rhythm: return String(localized: "仅节奏", bundle: AppLanguage.bundle)
        case .vocals: return String(localized: "仅人声", bundle: AppLanguage.bundle)
        }
    }
}

/// 音乐触感强度档位。
enum MusicHapticsIntensity: String, CaseIterable, Identifiable, Sendable {
    case light
    case medium
    case strong

    var id: String { rawValue }
    var title: String {
        switch self {
        case .light: return String(localized: "轻柔", bundle: AppLanguage.bundle)
        case .medium: return String(localized: "适中", bundle: AppLanguage.bundle)
        case .strong: return String(localized: "强烈", bundle: AppLanguage.bundle)
        }
    }

    var gain: Float {
        switch self {
        case .light: return 0.45
        case .medium: return 0.72
        case .strong: return 1.0
        }
    }
}

/// 「音乐触感」（实验性，仅 iPhone）：
/// 直接读取 `AudioSpectrum` 实时 PCM FFT 频谱与节拍/旋律瞬态（低频鼓点、中频人声、高频军鼓/镲片），
/// 配合自适应能量基线与冷却防抖，真实跟随当前歌曲的节奏与律动震动。
@MainActor
final class MusicHapticsEngine {
    static let shared = MusicHapticsEngine()

    static var isSupported: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }

    private var engine: CHHapticEngine?
    private var timer: Timer?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    // 实时频谱能量自适应移动均值与防抖时间戳
    private var avgBass: Float = 0.08
    private var avgMid: Float = 0.08
    private var avgHigh: Float = 0.06
    private var lastBassHit: TimeInterval = 0
    private var lastHighHit: TimeInterval = 0
    private var lastVocalHit: TimeInterval = 0
    private var lastPeakTimestamp: TimeInterval = 0
    private var lastWordKey: String = ""

    private init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil
        )
    }

    func syncWithSettings() {
        guard Self.isSupported else { stop(); return }
        if SettingsManager.shared.musicHapticsEnabled {
            bindPlaybackIfNeeded()
            if PlayerService.shared.isPlaying { start() } else { pause() }
        } else {
            stop()
        }
    }

    private func bindPlaybackIfNeeded() {
        guard cancellables.isEmpty else { return }
        PlayerService.shared.$isPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self else { return }
                guard SettingsManager.shared.musicHapticsEnabled else { self.stop(); return }
                if playing { self.start() } else { self.pause() }
            }
            .store(in: &cancellables)
    }

    private func start() {
        guard Self.isSupported, UIApplication.shared.applicationState == .active else { return }
        if engine == nil {
            do {
                let eng = try CHHapticEngine()
                eng.isAutoShutdownEnabled = true
                eng.resetHandler = { [weak self] in
                    Task { @MainActor in self?.started = false }
                }
                eng.stoppedHandler = { [weak self] _ in
                    Task { @MainActor in self?.started = false }
                }
                engine = eng
            } catch {
                return
            }
        }
        if !started {
            do {
                try engine?.start()
                started = true
            } catch {
                return
            }
        }
        if timer == nil {
            // 30Hz 采样与实时音频 FFT 帧率对齐，精准捕捉鼓点与人声起音。
            let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    private func pause() {
        timer?.invalidate()
        timer = nil
        avgBass = 0.08
        avgMid = 0.08
        avgHigh = 0.06
        lastBassHit = 0
        lastHighHit = 0
        lastVocalHit = 0
        lastPeakTimestamp = 0
        lastWordKey = ""
    }

    func stop() {
        pause()
        cancellables.removeAll()
        engine?.stop(completionHandler: nil)
        engine = nil
        started = false
    }

    @objc private func appDidEnterBackground() { pause() }

    @objc private func appWillEnterForeground() {
        if SettingsManager.shared.musicHapticsEnabled && PlayerService.shared.isPlaying {
            start()
        }
    }

    private func tick() {
        let settings = SettingsManager.shared
        guard settings.musicHapticsEnabled, PlayerService.shared.isPlaying, let engine else {
            pause()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let gain = settings.musicHapticsIntensity.gain
        let mode = settings.musicHapticsMode
        let peaks = AudioSpectrum.shared.peekOnsets()
        let hasLiveAudio = (now - peaks.sampleTime) < 0.25

        if hasLiveAudio {
            let bassEnergy = (peaks.bands[0] + peaks.bands[1]) * 0.5
            let midEnergy = (peaks.bands[2] + peaks.bands[3] + peaks.bands[4]) / 3.0
            let highEnergy = (peaks.bands[5] + peaks.bands[6] + peaks.bands[7]) / 3.0

            let bassFlux = bassEnergy - avgBass
            let midFlux = midEnergy - avgMid
            let highFlux = highEnergy - avgHigh

            // 自适应指数移动平均基线，自动适应轻音乐与强节奏电音的响度差异。
            avgBass = avgBass * 0.86 + bassEnergy * 0.14
            avgMid = avgMid * 0.88 + midEnergy * 0.12
            avgHigh = avgHigh * 0.88 + highEnergy * 0.12

            let isFreshOnset = peaks.timestamp > lastPeakTimestamp

            // 1. 节奏/低频底鼓与高频军鼓瞬态
            if mode == .full || mode == .rhythm {
                let bassTrigger = (isFreshOnset && peaks.bass > 0.16) || (bassFlux > max(0.08, avgBass * 0.38) && bassEnergy > 0.14)
                if bassTrigger && (now - lastBassHit) >= 0.13 {
                    lastBassHit = now
                    let strength = min(1.0, max(peaks.bass, bassFlux * 2.4 + bassEnergy * 0.45))
                    let intensity = gain * (0.45 + 0.55 * strength)
                    let sharpness: Float = 0.22 + 0.16 * strength
                    playTransient(engine: engine, intensity: intensity, sharpness: sharpness)
                } else if highFlux > max(0.10, avgHigh * 0.48) && highEnergy > 0.12 && (now - lastHighHit) >= 0.11 && (now - lastBassHit) >= 0.06 {
                    lastHighHit = now
                    let strength = min(1.0, highFlux * 2.2)
                    playTransient(engine: engine, intensity: gain * (0.28 + 0.34 * strength), sharpness: 0.76)
                }
            }

            // 2. 人声/旋律中频律动
            if mode == .full || mode == .vocals {
                let vocalTrigger = (isFreshOnset && peaks.melody > 0.18) || (midFlux > max(0.09, avgMid * 0.42) && midEnergy > 0.15)
                if vocalTrigger && (now - lastVocalHit) >= 0.18 {
                    lastVocalHit = now
                    let strength = min(1.0, max(peaks.melody, midFlux * 2.2 + midEnergy * 0.35))
                    let dur = TimeInterval(0.06 + 0.09 * strength)
                    playContinuous(engine: engine, intensity: gain * (0.32 + 0.42 * strength), sharpness: 0.48, duration: dur)
                }
            }

            if isFreshOnset { lastPeakTimestamp = peaks.timestamp }
            return
        }

        // 音频流暂不可 tap 时的兜底：仅跟随真实逐字/歌词起音，不再使用固定 120 BPM 假拍。
        guard mode == .full || mode == .vocals else { return }
        let player = PlayerService.shared
        let time = player.livePlaybackTime
        if let lyrics = player.lyrics,
           let idx = player.lyricsCursor.activeIndex,
           lyrics.lines.indices.contains(idx) {
            let line = lyrics.lines[idx]
            if let words = line.words,
               let wIdx = words.lastIndex(where: { time >= $0.start && time <= $0.end }) {
                let key = "\(idx):\(wIdx)"
                if key != lastWordKey {
                    lastWordKey = key
                    let dur = min(0.18, max(0.05, words[wIdx].duration * 0.5))
                    playContinuous(engine: engine, intensity: gain * 0.52, sharpness: 0.44, duration: dur)
                }
            }
        }
    }

    private func playTransient(engine: CHHapticEngine, intensity: Float, sharpness: Float) {
        let clampedI = max(0.06, min(1, intensity))
        let clampedS = max(0.06, min(1, sharpness))
        let event = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: clampedI),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: clampedS)
            ],
            relativeTime: 0
        )
        play(engine: engine, events: [event])
    }

    private func playContinuous(engine: CHHapticEngine, intensity: Float, sharpness: Float, duration: TimeInterval) {
        let clampedI = max(0.06, min(1, intensity))
        let clampedS = max(0.06, min(1, sharpness))
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: clampedI),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: clampedS)
            ],
            relativeTime: 0,
            duration: duration
        )
        play(engine: engine, events: [event])
    }

    private func play(engine: CHHapticEngine, events: [CHHapticEvent]) {
        guard started else { return }
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            started = false
        }
    }
}
#endif
