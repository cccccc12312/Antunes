#if os(iOS)
import UIKit
#endif
import CommonCrypto
import Compression
import Foundation
import Security

/// 四平台官方听歌时长上报服务（网易云 NCBL、QQ imusic_tj、汽水 applog+played_media、酷狗 grade_info）。
/// iOS / macOS 共用；采用真实收听时钟（uptime 锚点差分）分段结算，暂停报增量、切歌/播完报余量，
/// 误触 <5s 不报、曲长封顶、每日 24h 上限、发送前失败落盘待补、已发出永不重发。
@MainActor
final class DurationReporter {
    static let shared = DurationReporter()
    static let statsDidChangeNotification = Notification.Name("antunes.durationReporter.statsDidChange")

    enum Platform: String, Codable, CaseIterable, Sendable {
        case netease
        case qq
        case qishui
        case kugou
    }

    /// 返回给设置页展示的平台今日上报时长、待补报时长与最近上报时间摘要。
    func reportedTimeSummary(for platform: Platform) -> String {
        let seconds = DurationReporterStorage.dailyReportedSeconds(for: platform)
        let pending = DurationReporterStorage.pendingSeconds(for: platform)
        let lastDate = DurationReporterStorage.lastReportedAt(for: platform)
        if pending > 0 {
            let pendingText = String(localized: "待补报 \(Self.formatDuration(pending))", bundle: AppLanguage.bundle)
            if seconds > 0 {
                return "\(Self.formatDuration(seconds)) · \(pendingText)"
            }
            return pendingText
        }
        if seconds > 0 {
            let durationText = Self.formatDuration(seconds)
            if let lastDate {
                return "\(durationText) · \(Self.formatClock(lastDate))"
            }
            return durationText
        }
        if let lastDate {
            return Self.formatPastDate(lastDate)
        }
        return String(localized: "未上报", bundle: AppLanguage.bundle)
    }

    struct ManualRefreshSummary: Sendable {
        let uploadedSegments: Int
        let uploadedSeconds: Int
        let remainingSegments: Int
        let remainingSeconds: Int
    }

    /// 手动刷新歌曲上报：先结算当前正在播放曲目的增量时长，再立即对所有已开启平台
    /// 强制补报本地队列中的待上报记录（忽略退避冷却与单次条数上限）。
    func manualRefreshAndFlush() async -> ManualRefreshSummary {
        if isPlaying && !sessionClosed && current != nil {
            accumulateListening()
            settleCurrentSegment(final: false, completed: false)
        }
        var uploadedSegments = 0
        var uploadedSeconds = 0
        var remainingSegments = 0
        var remainingSeconds = 0
        for platform in Platform.allCases where isEnabled(for: platform) {
            let creds = credentialsSnapshot(for: platform)
            let res = await worker.flush(platform: platform, credentials: creds, force: true)
            uploadedSegments += res.uploadedSegments
            uploadedSeconds += res.uploadedSeconds
            remainingSegments += res.remainingSegments
            remainingSeconds += res.remainingSeconds
        }
        NotificationCenter.default.post(name: Self.statsDidChangeNotification, object: nil)
        return ManualRefreshSummary(
            uploadedSegments: uploadedSegments,
            uploadedSeconds: uploadedSeconds,
            remainingSegments: remainingSegments,
            remainingSeconds: remainingSeconds
        )
    }

    private static func formatDuration(_ totalSeconds: Int) -> String {
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return minutes > 0 ? String(localized: "\(hours)小时\(minutes)分", bundle: AppLanguage.bundle) : String(localized: "\(hours)小时", bundle: AppLanguage.bundle)
        }
        if minutes > 0 {
            return secs > 0 ? String(localized: "\(minutes)分\(secs)秒", bundle: AppLanguage.bundle) : String(localized: "\(minutes)分", bundle: AppLanguage.bundle)
        }
        return String(localized: "\(secs)秒", bundle: AppLanguage.bundle)
    }

    private static func formatClock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    private static func formatPastDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return formatClock(date)
        }
        if calendar.isDateInYesterday(date) {
            return String(localized: "昨日 \(formatClock(date))", bundle: AppLanguage.bundle)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }

    struct TrackSnapshot: Equatable, Sendable {
        let platform: Platform
        let identityKey: String
        let name: String
        let artists: String
        let duration: TimeInterval
        let fee: Int
        // NetEase
        let neteaseTrackID: Int
        let neteaseSourceID: Int
        // QQ
        let qqMid: String
        let qqMediaMid: String
        let qqSongID: Int
        // Qishui
        let qishuiTrackID: String
        // Kugou
        let kugouHash: String
        let kugouMixSongID: String

        @MainActor
        init?(track: Track, sourceID: Int) {
            // QQ catalog rows can store the song MID only in the registry.
            // Explicit provider metadata wins over unrelated numeric ID collisions.
            let source = track.platformSong?.source.platform ?? CrossPlatformTrackMatcher.originPlatform(for: track)
            let artists = track.artistNames
            let duration = track.duration
            switch source {
            case .netease:
                guard track.id > 0 else { return nil }
                self.platform = .netease
                self.identityKey = "netease:\(track.id)"
                self.name = track.name
                self.artists = artists
                self.duration = duration
                self.fee = track.fee
                self.neteaseTrackID = track.id
                self.neteaseSourceID = sourceID > 0 ? sourceID : track.album.id
                self.qqMid = ""
                self.qqMediaMid = ""
                self.qqSongID = 0
                self.qishuiTrackID = ""
                self.kugouHash = ""
                self.kugouMixSongID = ""
            case .qq:
                let registered = QQMusicAuth.shared.trackMeta(for: track.id)
                let explicit = track.platformSong?.qqMid ?? ""
                let mid = explicit.isEmpty ? (registered?.mid ?? "") : explicit
                guard !mid.isEmpty else { return nil }
                self.platform = .qq
                self.identityKey = "qq:\(mid)"
                self.name = track.name
                self.artists = artists
                self.duration = duration
                self.fee = track.fee
                self.neteaseTrackID = 0
                self.neteaseSourceID = 0
                self.qqMid = mid
                self.qqMediaMid = track.platformSong?.qqMediaMid ?? (registered?.mid == mid ? registered?.mediaMid : nil) ?? ""
                self.qqSongID = 0
                self.qishuiTrackID = ""
                self.kugouHash = ""
                self.kugouMixSongID = ""
            case .qishui:
                guard let tid = track.platformSong?.qishui?.trackID, !tid.isEmpty else { return nil }
                self.platform = .qishui
                self.identityKey = "qishui:\(tid)"
                self.name = track.name
                self.artists = artists
                self.duration = duration
                self.fee = track.fee
                self.neteaseTrackID = 0
                self.neteaseSourceID = 0
                self.qqMid = ""
                self.qqMediaMid = ""
                self.qqSongID = 0
                self.qishuiTrackID = tid
                self.kugouHash = ""
                self.kugouMixSongID = ""
            case .kugou:
                let hash = track.platformSong?.kugouHash ?? ""
                let mixID = track.platformSong?.kugouMixSongID ?? track.platformSong?.kugouAlbumAudioId ?? ""
                guard !hash.isEmpty || !mixID.isEmpty else { return nil }
                self.platform = .kugou
                self.identityKey = "kugou:\(hash.isEmpty ? mixID : hash)"
                self.name = track.name
                self.artists = artists
                self.duration = duration
                self.fee = track.fee
                self.neteaseTrackID = 0
                self.neteaseSourceID = 0
                self.qqMid = ""
                self.qqMediaMid = ""
                self.qqSongID = 0
                self.qishuiTrackID = ""
                self.kugouHash = hash
                self.kugouMixSongID = mixID
            case .bodian, .spotify, .appleMusic:
                return nil
            }
        }
    }

    // MARK: - Active Session State

    private var current: TrackSnapshot?
    private var isPlaying = false
    private var accumulatedSeconds: TimeInterval = 0
    private var reportedSeconds: Int = 0
    private var anchorUptime: TimeInterval = 0
    private var startReported = false
    private var qqReportedAny = false
    private var qishuiProgressReported = false
    private var qishuiFinishReported = false
    private var sessionClosed = false

    private let worker = DurationReporterWorker()

    private init() {
        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.flushAllPending() }
        }
        #endif
    }

    // MARK: - Settings Gate

    func isEnabled(for platform: Platform) -> Bool {
        let s = SettingsManager.shared
        guard s.durationReportEnabled else { return false }
        switch platform {
        case .netease: return s.durationReportNetease
        case .qq: return s.durationReportQQ
        case .qishui: return s.durationReportQishui
        case .kugou: return s.durationReportKugou
        }
    }

    func settingsChanged(for platform: Platform?) {
        // Never count a disabled interval when reporting is re-enabled mid-song.
        if !sessionClosed, platform == nil || current?.platform == platform {
            resetSession(for: current, playing: isPlaying)
        }
        flushAllPending()
    }

    private func extraCredentials(_ platform: ProviderSongSource) -> [String: String] {
        let store = ExtraPlatformAuthStore.shared
        let accounts = store.savedPlaybackAccounts().filter { $0.platform == platform }
        let active = accounts.first { $0.id == store.activeAccountID }
        return (active ?? accounts.first)?.credentials ?? [:]
    }

    func reportRecentPlay(_ track: Track, sourceID: Int) async {
        guard SettingsManager.shared.durationReportEnabled else { return }
        if track.platformSong?.source == .bodian {
            guard let id = track.platformSong?.bodian?.musicID, !id.isEmpty else { return }
            let account = extraCredentials(.bodian)
            guard !account.isEmpty else { return }
            try? await BodianMusicAPI.shared.appendRecentPlay(musicID: id, account: account)
            return
        }
        guard let song = TrackSnapshot(track: track, sourceID: sourceID),
              isEnabled(for: song.platform) else { return }
        switch song.platform {
        case .qq:
            // QQ writes recent plays after accepting the first duration segment.
            return
        case .netease:
            let account = credentialsSnapshot(for: .netease)
            guard account["MUSIC_U"]?.isEmpty == false else { return }
            let client = MusicClient(configuration: .ephemeral, persistsCookies: false)
            client.setCookies(account)
            await MusicAPI.$homeClient.withValue(client) {
                await MusicAPI.scrobbleStart(trackID: track.id, sourceID: sourceID)
            }
        case .kugou:
            let account = extraCredentials(.kugou)
            guard !account.isEmpty, !song.kugouMixSongID.isEmpty else { return }
            try? await KugouMusicAPI(playlistCredentials: account)
                .uploadPlayHistory(songID: song.kugouMixSongID, playedAt: Date())
        case .qishui:
            let account = extraCredentials(.qishui)
            guard !account.isEmpty else { return }
            try? await QishuiMusicAPI.shared.appendRecentPlay(trackID: song.qishuiTrackID, using: account)
        }
    }

    // MARK: - Player Lifecycle Hooks

    func onTrackChanged(_ track: Track?, sourceID: Int, isPlaying playing: Bool) {
        let next = track.flatMap { TrackSnapshot(track: $0, sourceID: sourceID) }
        if next?.identityKey == current?.identityKey {
            if let next { current = next }
            onPlayingChanged(playing, track: track, sourceID: sourceID, progress: 0)
            return
        }
        if current != nil {
            accumulateListening()
            let completed = (current?.duration ?? 0) > 0 && accumulatedSeconds >= (current!.duration - 2)
            settleCurrentSegment(final: true, completed: completed)
        }
        resetSession(for: next, playing: playing)
        if playing { maybeReportStart(progress: 0) }
    }

    func onPlayingChanged(_ playing: Bool, track: Track?, sourceID: Int, progress: TimeInterval) {
        if let track {
            let snap = TrackSnapshot(track: track, sourceID: sourceID)
            if snap?.identityKey != current?.identityKey {
                onTrackChanged(track, sourceID: sourceID, isPlaying: playing)
                return
            }
        }
        guard playing != isPlaying else {
            if playing { maybeReportStart(progress: progress) }
            return
        }
        if playing {
            isPlaying = true
            anchorUptime = ProcessInfo.processInfo.systemUptime
            maybeReportStart(progress: progress)
        } else {
            isPlaying = false
            accumulateListening()
            settleCurrentSegment(final: false, completed: false)
        }
    }

    func onTrackCompleted(_ track: Track?, sourceID: Int) {
        if let track, current == nil {
            current = TrackSnapshot(track: track, sourceID: sourceID)
        }
        accumulateListening()
        settleCurrentSegment(final: true, completed: true)
        resetSession(for: current, playing: false)
        sessionClosed = true
    }

    func onTrackRestarted(_ track: Track, sourceID: Int, isPlaying playing: Bool) {
        let next = TrackSnapshot(track: track, sourceID: sourceID)
        // 仅当会话已关闭（如单曲循环重播）或曲目变化时重置，避免同曲播放中途重复触发。
        guard sessionClosed || next?.identityKey != current?.identityKey else {
            if playing { maybeReportStart(progress: 0) }
            return
        }
        accumulateListening()
        if current != nil && !sessionClosed {
            let completed = (current?.duration ?? 0) > 0 && accumulatedSeconds >= (current!.duration - 2)
            settleCurrentSegment(final: true, completed: completed)
        }
        resetSession(for: next, playing: playing)
        if playing { maybeReportStart(progress: 0) }
    }

    func onProgressUpdated(_ progress: TimeInterval) {
        guard isPlaying, !sessionClosed, let current, current.platform == .qishui else { return }
        guard isEnabled(for: .qishui), !qishuiProgressReported, progress > 0.5 else { return }
        qishuiProgressReported = true
        let seg = PendingSegment(
            platform: .qishui,
            kind: "progress",
            trackKey: current.qishuiTrackID,
            neteaseTrackID: 0, neteaseSourceID: 0, fee: 0,
            qqMid: "", qqMediaMid: "", qqSongID: 0, title: current.name, artists: current.artists,
            qishuiTrackID: current.qishuiTrackID, progress: progress,
            kugouHash: "", kugouMixSongID: "",
            duration: Int(current.duration.rounded()),
            seconds: 0, cumulativeSeconds: 0,
            interrupted: false, final: false, completed: false, first: false
        )
        enqueueAndFlush(seg)
    }

    func flushAllPending() {
        for platform in Platform.allCases where isEnabled(for: platform) {
            flushPending(for: platform)
        }
    }

    func flushPending(for platform: Platform) {
        guard isEnabled(for: platform) else { return }
        let creds = credentialsSnapshot(for: platform)
        Task { await worker.flush(platform: platform, credentials: creds) }
    }

    // MARK: - Segment Accounting

    private func resetSession(for snapshot: TrackSnapshot?, playing: Bool) {
        current = snapshot
        isPlaying = playing
        accumulatedSeconds = 0
        reportedSeconds = 0
        anchorUptime = playing ? ProcessInfo.processInfo.systemUptime : 0
        startReported = false
        qqReportedAny = false
        qishuiProgressReported = false
        qishuiFinishReported = false
        sessionClosed = false
    }

    private func accumulateListening() {
        if anchorUptime > 0 {
            accumulatedSeconds += max(0, ProcessInfo.processInfo.systemUptime - anchorUptime)
            anchorUptime = isPlaying ? ProcessInfo.processInfo.systemUptime : 0
        }
    }

    private func maybeReportStart(progress: TimeInterval) {
        guard isPlaying, !sessionClosed, let current else { return }
        guard isEnabled(for: current.platform) else { return }

        switch current.platform {
        case .netease:
            guard !startReported, current.neteaseTrackID > 0 else { return }
            startReported = true
            let creds = credentialsSnapshot(for: .netease)
            let snap = current
            Task {
                await worker.sendNeteaseStart(snapshot: snap, credentials: creds)
            }
        case .qishui:
            if !startReported {
                startReported = true
                let seg = PendingSegment(
                    platform: .qishui,
                    kind: "start",
                    trackKey: current.qishuiTrackID,
                    neteaseTrackID: 0, neteaseSourceID: 0, fee: 0,
                    qqMid: "", qqMediaMid: "", qqSongID: 0, title: current.name, artists: current.artists,
                    qishuiTrackID: current.qishuiTrackID, progress: 0,
                    kugouHash: "", kugouMixSongID: "",
                    duration: Int(current.duration.rounded()),
                    seconds: 0, cumulativeSeconds: 0,
                    interrupted: false, final: false, completed: false, first: false
                )
                enqueueAndFlush(seg)
            }
            if !qishuiProgressReported && progress > 0.5 {
                onProgressUpdated(progress)
            }
        case .qq, .kugou:
            break
        }
    }

    private func settleCurrentSegment(final: Bool, completed: Bool) {
        guard !sessionClosed, let current else { return }
        guard isEnabled(for: current.platform) else {
            if final { sessionClosed = true }
            return
        }
        let cap = current.duration > 0 ? Int(current.duration.rounded()) : Int.max
        let cappedPlayed = min(Int(accumulatedSeconds), cap)
        let segment = cappedPlayed - reportedSeconds
        let minimum = completed ? 1 : 5
        // 汽水播完切歌前若暂停已把整首秒数报满，segment=0 仍要补发一次
        // audio_finish + player_metrics(finish)（每曲最多一次）。
        let finishCatchUp = current.platform == .qishui && final && !qishuiFinishReported && cappedPlayed >= minimum
        guard (segment >= minimum || finishCatchUp), cappedPlayed < 3 * 3600 else {
            if final { sessionClosed = true }
            return
        }
        let dailyAllowance = 24 * 3600 - DurationReporterStorage.dailyReportedSeconds(for: current.platform)
        guard dailyAllowance > 0 || finishCatchUp else {
            reportedSeconds += segment
            if final { sessionClosed = true }
            return
        }
        let reportSeconds = max(0, min(segment, dailyAllowance))
        let cumulative = max(cappedPlayed, reportedSeconds + reportSeconds)
        let isFirstQQ = current.platform == .qq && !qqReportedAny
        if current.platform == .qq { qqReportedAny = true }

        let pending = PendingSegment(
            platform: current.platform,
            kind: "duration",
            trackKey: current.identityKey,
            neteaseTrackID: current.neteaseTrackID,
            neteaseSourceID: current.neteaseSourceID,
            fee: current.fee,
            qqMid: current.qqMid,
            qqMediaMid: current.qqMediaMid,
            qqSongID: current.qqSongID,
            title: current.name,
            artists: current.artists,
            qishuiTrackID: current.qishuiTrackID,
            progress: 0,
            kugouHash: current.kugouHash,
            kugouMixSongID: current.kugouMixSongID,
            duration: max(0, Int(current.duration.rounded())),
            seconds: reportSeconds,
            cumulativeSeconds: cumulative,
            interrupted: !completed,
            final: final,
            completed: completed,
            first: isFirstQQ
        )
        reportedSeconds += segment
        if final {
            if current.platform == .qishui { qishuiFinishReported = true }
            sessionClosed = true
        }
        enqueueAndFlush(pending)
    }

    private func enqueueAndFlush(_ segment: PendingSegment) {
        let creds = credentialsSnapshot(for: segment.platform)
        Task {
            await worker.enqueueAndFlush(segment, credentials: creds)
        }
    }

    // MARK: - Credential Snapshot (Active First, Fallback to Saved Same-Platform)

    private func credentialsSnapshot(for platform: Platform) -> [String: String] {
        switch platform {
        case .netease:
            let active = MusicClient.shared.authenticationCookies()
            if active["MUSIC_U"]?.isEmpty == false { return active }
            return AccountStore.shared.savedPlaybackAccounts().first?.credentials ?? [:]
        case .qq:
            let accounts = QQMusicAuth.shared.savedPlaybackAccounts()
            if QQMusicAuth.shared.isLoggedIn,
               let active = accounts.first(where: { $0.id == QQMusicAuth.shared.uin }) {
                return active.credentials
            }
            return accounts.first?.credentials ?? [:]
        case .qishui: return extraCredentials(.qishui)
        case .kugou: return extraCredentials(.kugou)
        }
    }
}

// MARK: - Pending Segment Model & Persistence

private struct PendingSegment: Codable, Sendable {
    var id: String = UUID().uuidString
    let platform: DurationReporter.Platform
    let kind: String // "duration" | "start" | "progress"
    let trackKey: String
    let neteaseTrackID: Int
    let neteaseSourceID: Int
    let fee: Int
    let qqMid: String
    let qqMediaMid: String
    let qqSongID: Int
    let title: String
    let artists: String
    let qishuiTrackID: String
    let progress: Double
    let kugouHash: String
    let kugouMixSongID: String
    let duration: Int
    let seconds: Int
    let cumulativeSeconds: Int
    let interrupted: Bool
    let final: Bool
    let completed: Bool
    let first: Bool
    var queuedAt: Int64 = Int64(Date().timeIntervalSince1970)
    var attemptCount: Int = 0
    var nextAttemptAt: Int64 = 0
    var attempted: Bool = false
}

private enum DurationReporterStorage {
    private static let shanghaiTZ = TimeZone(identifier: "Asia/Shanghai") ?? .current

    static func dailyDateKey() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-M-d"
        formatter.timeZone = shanghaiTZ
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    static func dailyReportedSeconds(for platform: DurationReporter.Platform) -> Int {
        let defaults = UserDefaults.standard
        let dateKey = "antunes.dr.dailyDate.\(platform.rawValue)"
        let secKey = "antunes.dr.dailySeconds.\(platform.rawValue)"
        guard defaults.string(forKey: dateKey) == dailyDateKey() else { return 0 }
        return defaults.integer(forKey: secKey)
    }

    static func addDailyReportedSeconds(_ seconds: Int, for platform: DurationReporter.Platform) {
        guard seconds > 0 else { return }
        let defaults = UserDefaults.standard
        let dateKey = "antunes.dr.dailyDate.\(platform.rawValue)"
        let secKey = "antunes.dr.dailySeconds.\(platform.rawValue)"
        let lastKey = "antunes.dr.lastReportedAt.\(platform.rawValue)"
        let current = dailyReportedSeconds(for: platform)
        defaults.set(dailyDateKey(), forKey: dateKey)
        defaults.set(current + seconds, forKey: secKey)
        defaults.set(Date().timeIntervalSince1970, forKey: lastKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: DurationReporter.statsDidChangeNotification, object: nil)
        }
    }

    static func lastReportedAt(for platform: DurationReporter.Platform) -> Date? {
        let ts = UserDefaults.standard.double(forKey: "antunes.dr.lastReportedAt.\(platform.rawValue)")
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static func persistedValue(forKey key: String, generator: () -> String) -> String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: key), !existing.isEmpty { return existing }
        let value = generator()
        defaults.set(value, forKey: key)
        return value
    }

    static func queueURL(for platform: DurationReporter.Platform) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Antunes/DurationReporter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pending-\(platform.rawValue).json")
    }

    static func loadQueue(for platform: DurationReporter.Platform) -> [PendingSegment] {
        guard let data = try? Data(contentsOf: queueURL(for: platform)),
              let list = try? JSONDecoder().decode([PendingSegment].self, from: data) else {
            return []
        }
        return list
    }

    static func saveQueue(_ list: [PendingSegment], for platform: DurationReporter.Platform) {
        let url = queueURL(for: platform)
        if list.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: url, options: .atomic)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: DurationReporter.statsDidChangeNotification, object: nil)
        }
    }

    static func pendingSeconds(for platform: DurationReporter.Platform) -> Int {
        loadQueue(for: platform)
            .filter { $0.kind == "duration" && $0.seconds > 0 }
            .reduce(0) { $0 + $1.seconds }
    }
}

// MARK: - Background Worker (All 4 Platform Protocols)

private actor DurationReporterWorker {
    private enum SendOutcome {
        case accepted
        case preSendFailed
        case drop
    }

    private var flushing: Set<DurationReporter.Platform> = []
    private var qqVkeyCache: [String: (vkey: String, at: TimeInterval)] = [:]
    private var qqVkeyCooldown: [String: TimeInterval] = [:]
    private let qishuiSessionID = UUID().uuidString
    private let qishuiLaunchUptime = ProcessInfo.processInfo.systemUptime
    private var qishuiReportCount = 0
    private var qishuiRetryTask: Task<Void, Never>?

    func enqueueAndFlush(_ segment: PendingSegment, credentials: [String: String]) async {
        var list = DurationReporterStorage.loadQueue(for: segment.platform)
        list.append(segment)
        let limit = segment.platform == .netease ? 50 : 100
        if list.count > limit { list.removeFirst(list.count - limit) }
        DurationReporterStorage.saveQueue(list, for: segment.platform)
        await flush(platform: segment.platform, credentials: credentials)
    }

    struct FlushResult: Sendable {
        let uploadedSegments: Int
        let uploadedSeconds: Int
        let remainingSegments: Int
        let remainingSeconds: Int
    }

    @discardableResult
    func flush(platform: DurationReporter.Platform, credentials: [String: String], force: Bool = false) async -> FlushResult {
        guard !flushing.contains(platform) else {
            let rem = DurationReporterStorage.loadQueue(for: platform).filter { $0.kind == "duration" && $0.seconds > 0 }
            return FlushResult(uploadedSegments: 0, uploadedSeconds: 0, remainingSegments: rem.count, remainingSeconds: rem.reduce(0) { $0 + $1.seconds })
        }
        flushing.insert(platform)
        defer { flushing.remove(platform) }

        let now = Int64(Date().timeIntervalSince1970)
        var list = DurationReporterStorage.loadQueue(for: platform)
        // 清理过期记录（> 7 天）；之前未完成发送的 attempted 记录在手动刷新或重启后恢复为可补报，不静默丢弃。
        var changed = false
        list = list.compactMap { seg in
            guard now - seg.queuedAt <= 7 * 24 * 3600 else { changed = true; return nil }
            if seg.attempted {
                var copy = seg
                copy.attempted = false
                changed = true
                return copy
            }
            return seg
        }
        if changed {
            DurationReporterStorage.saveQueue(list, for: platform)
        }

        let maxPerFlush = force ? 100 : (platform == .netease ? 5 : 3)
        var tried = 0
        var uploadedSegments = 0
        var uploadedSeconds = 0
        while tried < maxPerFlush {
            guard await DurationReporter.shared.isEnabled(for: platform) else { break }
            list = DurationReporterStorage.loadQueue(for: platform)
            guard let index = list.firstIndex(where: { !$0.attempted && (force || $0.nextAttemptAt <= now) }) else {
                break
            }
            var segment = list[index]
            segment.attempted = true
            list[index] = segment
            DurationReporterStorage.saveQueue(list, for: platform)
            tried += 1

            let outcome: SendOutcome
            switch platform {
            case .netease:
                outcome = await sendNeteaseDuration(segment: segment, credentials: credentials)
            case .qq:
                outcome = await sendQQSegment(segment: segment, credentials: credentials)
            case .qishui:
                outcome = await sendQishuiSegment(segment: segment, credentials: credentials)
            case .kugou:
                outcome = await sendKugouSegment(segment: segment, credentials: credentials)
            }

            list = DurationReporterStorage.loadQueue(for: platform)
            let foundIndex = list.firstIndex(where: { $0.id == segment.id })
            switch outcome {
            case .preSendFailed:
                let attempts = segment.attemptCount + 1
                let delay: Int64
                if platform == .qishui {
                    delay = attempts <= 1 ? 10 : (attempts == 2 ? 30 : Int64(min(60 * (1 << min(attempts - 3, 5)), 1800)))
                } else {
                    delay = Int64(min(60 * (1 << min(attempts - 1, 5)), 1800))
                }
                segment.attempted = false
                segment.attemptCount = attempts
                segment.nextAttemptAt = now + delay
                segment.queuedAt = now
                if let idx = foundIndex { list[idx] = segment }
                DurationReporterStorage.saveQueue(list, for: platform)
                if platform == .qishui {
                    scheduleQishuiRetry(afterSeconds: delay)
                }
                let rem = list.filter { $0.kind == "duration" && $0.seconds > 0 }
                return FlushResult(uploadedSegments: uploadedSegments, uploadedSeconds: uploadedSeconds,
                                   remainingSegments: rem.count, remainingSeconds: rem.reduce(0) { $0 + $1.seconds })
            case .accepted:
                if let idx = foundIndex { list.remove(at: idx) }
                DurationReporterStorage.saveQueue(list, for: platform)
                if segment.kind == "duration" && segment.seconds > 0 {
                    DurationReporterStorage.addDailyReportedSeconds(segment.seconds, for: platform)
                    uploadedSegments += 1
                    uploadedSeconds += segment.seconds
                }
            case .drop:
                if let idx = foundIndex { list.remove(at: idx) }
                DurationReporterStorage.saveQueue(list, for: platform)
            }
        }
        let rem = DurationReporterStorage.loadQueue(for: platform).filter { $0.kind == "duration" && $0.seconds > 0 }
        return FlushResult(uploadedSegments: uploadedSegments, uploadedSeconds: uploadedSeconds,
                           remainingSegments: rem.count, remainingSeconds: rem.reduce(0) { $0 + $1.seconds })
    }

    // MARK: - 1. NetEase NCBL v3

    func sendNeteaseStart(snapshot: DurationReporter.TrackSnapshot, credentials: [String: String]) async {
        _ = await uploadNCBL(
            action: "_plv",
            trackID: snapshot.neteaseTrackID,
            sourceID: snapshot.neteaseSourceID,
            duration: max(0, Int(snapshot.duration.rounded())),
            fee: snapshot.fee,
            playedSeconds: -1,
            interrupted: false,
            credentials: credentials
        )
    }

    private func sendNeteaseDuration(segment: PendingSegment, credentials: [String: String]) async -> SendOutcome {
        await uploadNCBL(
            action: "_pld",
            trackID: segment.neteaseTrackID,
            sourceID: segment.neteaseSourceID,
            duration: segment.duration,
            fee: segment.fee,
            playedSeconds: segment.seconds,
            interrupted: segment.interrupted,
            credentials: credentials
        )
    }

    private func uploadNCBL(
        action: String,
        trackID: Int,
        sourceID: Int,
        duration: Int,
        fee: Int,
        playedSeconds: Int,
        interrupted: Bool,
        credentials: [String: String]
    ) async -> SendOutcome {
        guard let musicU = credentials["MUSIC_U"], !musicU.isEmpty else { return .preSendFailed }
        let deviceID = DurationReporterStorage.persistedValue(forKey: "antunes.dr.ncblDeviceID") {
            Self.randomHex(byteCount: 26, uppercase: true)
        }
        let wnmcid = DurationReporterStorage.persistedValue(forKey: "antunes.dr.ncblWNMCID") {
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            let rnd = Self.randomBytes(6)
            let prefix = String(rnd.map { letters[Int($0) % 26] })
            let ms = Int64(Date().timeIntervalSince1970 * 1000)
            return "\(prefix).\(ms).01.0"
        }
        let nmtid = DurationReporterStorage.persistedValue(forKey: "antunes.dr.ncblNMTID") {
            Self.randomHex(byteCount: 16, uppercase: false)
        }
        let nuid = DurationReporterStorage.persistedValue(forKey: "antunes.dr.ncblNuid") {
            Self.randomHex(byteCount: 32, uppercase: false)
        }
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let pairs: [(String, String)] = [
            ("JSESSIONID-WYYY", ""),
            ("MUSIC_U", musicU),
            ("NMTID", nmtid),
            ("WEVNSM", "1.0.0"),
            ("WNMCID", wnmcid),
            ("__csrf", credentials["__csrf"] ?? ""),
            ("__remember_me", "true"),
            ("_iuqxldmzr_", "33"),
            ("_ntes_nnid", "\(nuid),\(ms)"),
            ("_ntes_nuid", nuid),
            ("appver", "3.1.35.205293"),
            ("channel", "netease"),
            ("clientSign", "18:C0:4D:B9:8F:FE@@@453832335F384641365F424635335F303030315F303031425F343434415F343643365F333638332@@@@@@6ff673ef74955b38bce2fa8562d95c976ed4758b1227c4e9ee345987cee17bc9"),
            ("deviceId", deviceID),
            ("mode", ""),
            ("ntes_kaola_ad", "1"),
            ("os", "pc"),
            ("osver", "Microsoft-Windows-10-Professional-build-19045-64bit"),
        ]
        var metaObj: [String: String] = [:]
        var cookieParts: [String] = []
        for (k, v) in pairs {
            cookieParts.append("\(k)=\(v)")
            if k != "__remember_me" { metaObj[k] = v }
        }
        guard let metaData = try? JSONSerialization.data(withJSONObject: metaObj),
              metaData.count < 60000 else { return .drop }

        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        let tidStr = String(trackID)
        let sidStr = String(sourceID)
        let recordDict: [String: Any]
        if action == "_plv" {
            let addRefer = "[F:63][\(nowMS)#933#3.1.35#205293#c9156c3][e][2][23][cell_pc_songlist_song:2|page_pc_songlist_songflow|page_mine_like_music][\(tidStr):song:x:x|:::|\(sidStr):list::]"
            recordDict = [
                "mode": "circulation", "download": 0, "alg": "", "status": "front",
                "id": tidStr, "bitrate": 320, "type": "song", "is_listentogether": 0,
                "source": "list", "is_heart": 0, "resource_ratio": "",
                "resource_time": duration, "musiceffect_id": "", "app_mode": 2,
                "bitrate_level": "exhigh", "_addrefer": addRefer,
                "_multirefers": [
                    "[F:26][s][18][_ai]", "[F:26][s][12][_ai]",
                    "[F:63][\(nowMS)#933#3.1.35#205293#c9156c3][e][2][8][cell_pc_main_tab_entrance:6|page_pc_main_tab][我喜欢的音乐:spm::|:::]",
                    "[F:26][s][5][_ai]", "[F:26][s][0][_ai]",
                ],
                "vipType": "0", "fee": fee, "file": 4, "rightSource": 0,
                "sourceId": sidStr, "sourcetype": "track", "libra_abt": "",
                "channel": "netease", "curStartChannel": "",
            ]
        } else {
            let played = max(0, min(playedSeconds, max(duration, 0)))
            let addRefer = "[F:63][\(nowMS)#616#3.1.35#205293#c9156c3][e][2][92][btn_pc_cover_play|cell_pc_songlist_song:6|page_pc_songlist_songflow|page_mine_like_music][:::|\(tidStr):song:x:x|:::|\(sidStr):list::]"
            recordDict = [
                "mode": "circulation", "download": 0, "alg": "", "status": "front",
                "id": tidStr, "time": played, "type": "song", "is_listentogether": 0,
                "source": "list", "is_heart": 0, "realtime": played,
                "resource_ratio": "", "resource_time": duration,
                "musiceffect_id": "1001", "app_mode": 1, "lyriceffect": "default",
                "displayMode": "classic", "bitrate": 320, "bitrate_level": "exhigh",
                "_addrefer": addRefer,
                "_multirefers": [
                    "[F:26][s][87][_ai]", "[F:26][s][81][_ai]", "[F:26][s][75][_ai]",
                    "[F:26][s][69][_ai]", "[F:26][s][63][_ai]",
                ],
                "vipType": "0", "fee": fee, "file": 4, "rightSource": 0,
                "sourceId": sidStr, "sourcetype": "track",
                "end": interrupted ? "interrupt" : "playend", "libra_abt": "",
                "channel": "netease", "curStartChannel": "",
            ]
        }
        guard let recordJSON = try? JSONSerialization.data(withJSONObject: recordDict),
              let recordStr = String(data: recordJSON, encoding: .utf8) else { return .drop }
        let line = "\(Int64(Date().timeIntervalSince1970))\u{01}\(action)\u{01}\(recordStr)"
        let payload = Self.ncblEncrypt(meta: metaData, body: Data(line.utf8))

        let boundary = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let randSuffix = UInt32.random(in: 1...UInt32.max)
        let fileName = "op_\(10000 + (randSuffix % 90000))_0_\(randSuffix)"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".utf8))
        body.append(Data("Content-Type: multipart/form-data\r\n\r\n".utf8))
        body.append(payload)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let cookieHeader = cookieParts.joined(separator: "; ")
        let hosts = ["https://clientlog3.music.163.com", "https://music.163.com"]
        for (idx, host) in hosts.enumerated() {
            guard let url = URL(string: "\(host)/api/clientlog/encrypt/upload?multiupload=true") else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpShouldHandleCookies = false
            req.timeoutInterval = 15
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.setValue("https://music.163.com/di", forHTTPHeaderField: "Referer")
            req.setValue("Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.35", forHTTPHeaderField: "User-Agent")
            req.setValue("gzip,deflate", forHTTPHeaderField: "Accept-Encoding")
            req.setValue("zh-CN,zh;q=0.8", forHTTPHeaderField: "Accept-Language")
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            req.httpBody = body

            let (data, status, err) = await Self.ephemeralRequest(.netease, req)
            if let err {
                if Self.isConnectFailure(err) {
                    if idx + 1 < hosts.count { continue }
                    return .preSendFailed
                }
                return .drop
            }
            guard (200..<300).contains(status),
                  let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let code = root["code"] as? Int, code == 200,
                  let payloadDict = root["data"] as? [String: Any],
                  let files = payloadDict["successfiles"] as? [String],
                  files.contains(fileName) else {
                return .drop
            }
            return .accepted
        }
        return .preSendFailed
    }

    // MARK: - 2. QQ Music imusic_tj

    private struct QQCreds {
        let musicID: String
        let authst: String
        let loginKey: String
        let gtkKey: String
        let loginType: Int
        let cookie: String
    }

    private func deriveQQCreds(_ raw: [String: String]) -> QQCreds? {
        guard !raw.isEmpty else { return nil }
        var map: [String: String] = [:]
        for (k, v) in raw { map[k.lowercased()] = v.trimmingCharacters(in: .whitespacesAndNewlines) }

        func usableID(_ value: String?) -> String? {
            guard var s = value?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            if s.hasPrefix("o") { s.removeFirst() }
            guard !s.isEmpty, s.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
            while s.count > 1 && s.hasPrefix("0") { s.removeFirst() }
            return s == "0" ? nil : s
        }
        func firstVal(_ keys: [String]) -> String? {
            for k in keys { if let v = map[k], !v.isEmpty { return v } }
            return nil
        }

        let musicID = ["str_musicid", "qqmusic_uin", "uin", "wxuin", "pt2gguin", "p_uin", "loginuin"]
            .compactMap { usableID(map[$0]) }.first
        guard let musicID,
              let authst = firstVal(["musickey", "qqmusic_key", "qm_keyst", "music_key", "wxskey", "wx_skey"]) else {
            return nil
        }
        let loginKey = firstVal(["qm_keyst", "qqmusic_key", "music_key", "wxskey", "musickey", "p_skey"]) ?? authst
        let gtkKey = firstVal(["qqmusic_key", "qm_keyst", "wxskey", "p_skey", "skey"]) ?? ""
        let isWechat = usableID(map["wxuin"]) != nil || (map["wxopenid"]?.isEmpty == false)
        var loginType = Int(map["music_login_type"] ?? "") ?? 0
        if loginType == 0 { loginType = Int(map["tmelogintype"] ?? "") ?? 0 }
        if loginType == 0 { loginType = isWechat ? 1 : 2 }

        var pairs: [String] = []
        if usableID(map["uin"]) == nil, let wx = map["wxuin"], !wx.isEmpty { pairs.append("uin=\(wx)") }
        for k in ["uin", "wxuin", "p_uin", "wxopenid", "qm_keyst", "qqmusic_key", "music_key",
                  "wxskey", "wx_skey", "musickey", "p_skey", "skey", "pt4_token", "str_musicid"] {
            if let v = map[k], !v.isEmpty { pairs.append("\(k)=\(v)") }
        }
        pairs.append("tmeLoginType=\(loginType)")
        return QQCreds(musicID: musicID, authst: authst, loginKey: loginKey, gtkKey: gtkKey,
                       loginType: loginType, cookie: pairs.joined(separator: "; "))
    }

    private func qqOpenUDID() -> String {
        DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.openUDID") {
            UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        }
    }
    private func qqAndroidID() -> String {
        DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.androidID") {
            Self.randomHex(byteCount: 8, uppercase: false)
        }
    }
    private func qqGUID() -> String {
        DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.guid") {
            String(Int.random(in: 100_000_000...999_999_999))
        }
    }
    private func qqROM() -> String {
        DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.rom") {
            "xiaomi/iarim/sagit:10/eomam.200122.001/\(Int.random(in: 1_000_000...9_999_999)):user/release-keys"
        }
    }
    private func qqQIMEI() -> (q16: String, q36: String) {
        let d = UserDefaults.standard
        if d.double(forKey: "antunes.dr.qq.qimeiExpiry") > Date().timeIntervalSince1970 {
            return (d.string(forKey: "antunes.dr.qq.qimei") ?? "",
                    d.string(forKey: "antunes.dr.qq.qimei36") ?? "")
        }
        return ("", "")
    }

    private func ensureQQQIMEI() async {
        if !qqQIMEI().q16.isEmpty { return }
        let appKey = "0AND0HD6FE4HY80F"
        let key = Self.randomHex(byteCount: 8, uppercase: false)
        let nonce = Self.randomHex(byteCount: 8, uppercase: false)
        let ts = Int64(Date().timeIntervalSince1970)
        let imei = DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.imei") {
            (0..<15).map { _ in String(Int.random(in: 0...9)) }.joined()
        }
        let kernel = DurationReporterStorage.persistedValue(forKey: "antunes.dr.qq.kernel") {
            "Linux 5.4.0-54-generic-\(Self.randomHex(byteCount: 4, uppercase: false)) (android-build@google.com)"
        }
        let utc = DateFormatter()
        utc.dateFormat = "yyyy-MM-dd HH:mm:ss"
        utc.timeZone = TimeZone(identifier: "UTC")
        utc.locale = Locale(identifier: "en_US_POSIX")
        let uptimes = utc.string(from: Date().addingTimeInterval(-Double(Int.random(in: 0..<14400))))
        let reserved: [String: Any] = [
            "harmony": "0", "clone": "0", "containe": "",
            "oz": "UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=",
            "oo": "Xecjt+9S1+f8Pz2VLSxgpw==", "kelong": "0", "uptimes": uptimes,
            "multiUser": "0", "bod": "Xiaomi", "dv": "sagit", "firstLevel": "",
            "manufact": "Xiaomi", "name": "MI 6", "host": "se.infra", "kernel": kernel,
        ]
        let reservedJSON = (try? JSONSerialization.data(withJSONObject: reserved))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let monthFmt = DateFormatter()
        monthFmt.dateFormat = "yyyy-MM"
        monthFmt.timeZone = TimeZone(identifier: "UTC")
        monthFmt.locale = Locale(identifier: "en_US_POSIX")
        let monthPrefix = monthFmt.string(from: Date())
        let dated: Set<Int> = [1, 2, 13, 14, 17, 18, 21, 22, 25, 26, 29, 30, 33, 34, 37, 38]
        var beacon = ""
        for i in 1...40 {
            let val: String
            if i == 3 { val = "0000000000000000" }
            else if i == 4 { val = Self.randomHex(byteCount: 8, uppercase: false).replacingOccurrences(of: "0", with: "1") }
            else if dated.contains(i) {
                val = String(format: "%@-01%06u.%09u", monthPrefix, UInt32.random(in: 0..<1_000_000), UInt32.random(in: 0..<1_000_000_000))
            } else { val = String(Int.random(in: 0..<10000)) }
            beacon += "k\(i):\(val);"
        }
        let payload: [String: Any] = [
            "androidId": qqAndroidID(), "platformId": 1, "appKey": appKey,
            "appVersion": "14.9.0.8", "beaconIdSrc": beacon, "brand": "Xiaomi",
            "channelId": "10003505", "cid": "", "imei": imei, "imsi": "", "mac": "",
            "model": "MI 6", "networkType": "unknown", "oaid": "",
            "osVersion": "Android 10,level 29", "qimei": "", "qimei36": "",
            "sdkVersion": "1.2.13.6", "targetSdkVersion": "33", "audit": "",
            "userId": "{}", "packageId": "com.tencent.qqmusic", "deviceType": "Phone",
            "sdkName": "", "reserved": reservedJSON,
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload),
              let keyData = key.data(using: .utf8),
              let encrypted = Self.aes128CBCEncrypt(data: payloadData, key: keyData, iv: keyData) else { return }
        let params = encrypted.base64EncodedString()
        guard let pubDER = Data(base64Encoded: "MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE="),
              let wrapped = Self.rsa1024PKCS1Encrypt(data: keyData, pubDER: pubDER) else { return }
        let wrappedKey = wrapped.base64EncodedString()
        let extra = "{\"appKey\":\"0AND0HD6FE4HY80F\"}"
        let sign = Self.md5Hex("\(wrappedKey)\(params)\(ts * 1000)\(nonce)ZdJqM15EeO2zWc08\(extra)", uppercase: false)
        let body: [String: Any] = [
            "app": 0, "os": 1,
            "qimeiParams": [
                "key": wrappedKey, "params": params,
                "time": String(ts), "nonce": nonce, "sign": sign, "extra": extra,
            ],
        ]
        guard let url = URL(string: "https://api.tencentmusic.com/tme/trpc/proxy"),
              let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("GetQimei", forHTTPHeaderField: "method")
        req.setValue("trpc.tme_datasvr.qimeiproxy.QimeiProxy", forHTTPHeaderField: "service")
        req.setValue("qimei_qq_android", forHTTPHeaderField: "appid")
        req.setValue("QQMusic", forHTTPHeaderField: "User-Agent")
        req.setValue(String(ts), forHTTPHeaderField: "timestamp")
        req.setValue(Self.md5Hex("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH\(ts)", uppercase: false), forHTTPHeaderField: "sign")
        req.httpBody = bodyData

        let (data, status, _) = await Self.ephemeralRequest(.qq, req)
        guard status == 200, let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var dataNode: Any? = root["data"]
        if let str = dataNode as? String {
            dataNode = try? JSONSerialization.jsonObject(with: Data(str.utf8))
        }
        if let dict = dataNode as? [String: Any], let inner = dict["data"] as? [String: Any] {
            dataNode = inner
        }
        guard let dict = dataNode as? [String: Any],
              let q16 = dict["q16"] as? String, !q16.isEmpty,
              let q36 = dict["q36"] as? String, !q36.isEmpty else { return }
        let d = UserDefaults.standard
        d.set(q16, forKey: "antunes.dr.qq.qimei")
        d.set(q36, forKey: "antunes.dr.qq.qimei36")
        d.set(Date().timeIntervalSince1970 + 86400, forKey: "antunes.dr.qq.qimeiExpiry")
    }

    private func qqDeviceComm() -> [String: Any] {
        let q = qqQIMEI()
        var comm: [String: Any] = [
            "ct": 11, "cv": 14090008, "v": 14090008, "chid": "10003505",
            "tmeAppID": "qqmusic", "QIMEI": q.q16, "QIMEI36": q.q36,
            "OpenUDID": qqOpenUDID(), "udid": qqOpenUDID(), "OpenUDID2": qqOpenUDID(),
            "aid": qqAndroidID(), "os_ver": "10", "phonetype": "MI 6",
            "devicelevel": 29, "newdevicelevel": 29, "rom": qqROM(),
        ]
        let d = UserDefaults.standard
        if let uid = d.string(forKey: "antunes.dr.qq.sessionUID"), !uid.isEmpty { comm["uid"] = uid }
        if let sid = d.string(forKey: "antunes.dr.qq.sessionSID"), !sid.isEmpty { comm["sid"] = sid }
        return comm
    }

    private func qqMusicu(module: String, method: String, param: [String: Any],
                          creds: QQCreds?, includeAuth: Bool) async -> (data: [String: Any]?, code: Int) {
        var comm = qqDeviceComm()
        if includeAuth, let creds {
            comm["qq"] = creds.musicID
            comm["authst"] = creds.authst
            comm["tmeLoginType"] = creds.loginType
        }
        let body: [String: Any] = ["comm": comm, "req_0": ["module": module, "method": method, "param": param]]
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return (nil, -1) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("QQMusic 14090008(android 10)", forHTTPHeaderField: "User-Agent")
        if let creds { req.setValue(creds.cookie, forHTTPHeaderField: "Cookie") }
        req.httpBody = bodyData

        let (data, _, err) = await Self.ephemeralRequest(.qq, req)
        guard err == nil, let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, -1) }
        let topCode = (root["code"] as? Int) ?? 0
        if topCode != 0 { return (nil, topCode) }
        guard let req0 = root["req_0"] as? [String: Any] else { return (nil, -3) }
        let code = (req0["code"] as? Int) ?? 0
        if code != 0 { return (nil, code) }
        let subcode = (req0["subcode"] as? Int) ?? 0
        if subcode != 0 { return (nil, subcode) }
        return (req0["data"] as? [String: Any], 0)
    }

    private func ensureQQSession() async -> (uid: String, sid: String)? {
        let d = UserDefaults.standard
        let uid = d.string(forKey: "antunes.dr.qq.sessionUID") ?? ""
        let sid = d.string(forKey: "antunes.dr.qq.sessionSID") ?? ""
        if !uid.isEmpty, !sid.isEmpty,
           d.string(forKey: "antunes.dr.qq.sessionDay") == DurationReporterStorage.dailyDateKey() {
            return (uid, sid)
        }
        let res = await qqMusicu(module: "music.getSession.session", method: "GetSession",
                                 param: ["uid": uid, "vkey": 0, "caller": uid.isEmpty ? 2 : 1],
                                 creds: nil, includeAuth: false)
        guard let session = res.data?["session"] as? [String: Any],
              let newUID = Self.stringVal(session["uid"]),
              let newSID = Self.stringVal(session["sid"]) else { return nil }
        d.set(newUID, forKey: "antunes.dr.qq.sessionUID")
        d.set(newSID, forKey: "antunes.dr.qq.sessionSID")
        d.set(DurationReporterStorage.dailyDateKey(), forKey: "antunes.dr.qq.sessionDay")
        return (newUID, newSID)
    }

    private func resolveQQIdentity(segment: PendingSegment, creds: QQCreds) async -> (songID: Int64, mediaMid: String)? {
        let d = UserDefaults.standard
        let songMid = segment.qqMid
        var songID = Int64(segment.qqSongID)
        var mediaMid = segment.qqMediaMid
        if songID == 0 {
            songID = (d.dictionary(forKey: "antunes.dr.qq.songIDs")?[songMid] as? NSNumber)?.int64Value ?? 0
        }
        if mediaMid.isEmpty {
            mediaMid = (d.dictionary(forKey: "antunes.dr.qq.mediaMids")?[songMid] as? String) ?? ""
        }
        if songID > 0 && !mediaMid.isEmpty { return (songID, mediaMid) }

        let res = await qqMusicu(module: "music.pf_song_detail_svr", method: "get_song_detail_yqq",
                                 param: ["song_type": 0, "song_mid": songMid],
                                 creds: creds, includeAuth: true)
        if let trackInfo = res.data?["track_info"] as? [String: Any] {
            if let mid = Self.stringVal(trackInfo["mid"]), mid != songMid { return nil }
            if songID == 0 { songID = (trackInfo["id"] as? NSNumber)?.int64Value ?? 0 }
            if mediaMid.isEmpty {
                let file = trackInfo["file"] as? [String: Any]
                mediaMid = Self.stringVal(file?["media_mid"])
                    ?? Self.stringVal(file?["strMediaMid"])
                    ?? Self.stringVal(file?["mediaMid"])
                    ?? Self.stringVal(trackInfo["strMediaMid"])
                    ?? Self.stringVal(trackInfo["media_mid"])
                    ?? Self.stringVal(trackInfo["mediaMid"]) ?? ""
            }
        }
        guard songID > 0 else { return nil }
        var idMap = d.dictionary(forKey: "antunes.dr.qq.songIDs") ?? [:]
        idMap[songMid] = NSNumber(value: songID)
        if idMap.count > 200, let first = idMap.keys.first { idMap.removeValue(forKey: first) }
        d.set(idMap, forKey: "antunes.dr.qq.songIDs")
        if !mediaMid.isEmpty {
            var mmMap = d.dictionary(forKey: "antunes.dr.qq.mediaMids") ?? [:]
            mmMap[songMid] = mediaMid
            if mmMap.count > 200, let first = mmMap.keys.first { mmMap.removeValue(forKey: first) }
            d.set(mmMap, forKey: "antunes.dr.qq.mediaMids")
        }
        return (songID, mediaMid)
    }

    private func extractQQVKey(_ data: [String: Any]) -> String? {
        guard let infos = data["midurlinfo"] as? [[String: Any]] else { return nil }
        for info in infos {
            if let vk = Self.stringVal(info["vkey"]) { return vk }
            if let purl = Self.stringVal(info["purl"]),
               let range = purl.range(of: "vkey=") {
                let val = String(purl[range.upperBound...]).components(separatedBy: "&").first ?? ""
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    private func fetchQQVKey(songMid: String, mediaMid: String, creds: QQCreds) async -> String? {
        let cacheKey = "\(creds.musicID)|\(songMid)|\(mediaMid)"
        let now = Date().timeIntervalSince1970
        if let cached = qqVkeyCache[cacheKey], now - cached.at < 900 { return cached.vkey }
        if let cd = qqVkeyCooldown[cacheKey], cd > now { return nil }

        let pref = mediaMid.isEmpty ? songMid : mediaMid
        var filenames: [String] = []
        for (prefix, ext) in [("M500", "mp3"), ("M800", "mp3"), ("C400", "m4a"), ("RS02", "mp3")] {
            for name in [
                "\(prefix)\(songMid)\(pref).\(ext)",
                "\(prefix)\(pref).\(ext)",
                "\(prefix)\(songMid)\(songMid).\(ext)",
                "\(prefix)\(songMid).\(ext)",
            ] where !filenames.contains(name) {
                filenames.append(name)
            }
        }
        let vkeyParam: [String: Any] = [
            "filename": filenames, "guid": qqGUID(),
            "songmid": Array(repeating: songMid, count: filenames.count),
            "songtype": Array(repeating: 0, count: filenames.count),
            "uin": creds.musicID, "loginflag": 1, "platform": "20",
        ]
        var hash: UInt32 = 5381
        for b in creds.gtkKey.utf8 { hash = hash &* 33 &+ UInt32(b) }
        let gtk = Int(hash & 0x7FFF_FFFF)
        let webBody: [String: Any] = [
            "comm": ["uin": Int64(creds.musicID) ?? 0, "format": "json", "ct": 19, "cv": 0, "g_tk": gtk, "authst": creds.loginKey],
            "req": ["module": "CDN.SrfCdnDispatchServer", "method": "GetCdnDispatch",
                    "param": ["guid": qqGUID(), "calltype": 0, "userip": ""]],
            "req_0": ["module": "vkey.GetVkeyServer", "method": "CgiGetVkey", "param": vkeyParam],
        ]
        var vkey: String?
        var transportFail = false
        if let jsonData = try? JSONSerialization.data(withJSONObject: webBody),
           let json = String(data: jsonData, encoding: .utf8),
           let encoded = json.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
           let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg?format=json&data=\(encoded)") {
            var req = URLRequest(url: url)
            req.timeoutInterval = 15
            req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0", forHTTPHeaderField: "User-Agent")
            req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
            req.setValue(creds.cookie, forHTTPHeaderField: "Cookie")
            let (data, status, err) = await Self.ephemeralRequest(.qq, req)
            if err != nil || status != 200 {
                transportFail = true
            } else if let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (root["code"] as? Int) == 0,
                      let req0 = root["req_0"] as? [String: Any],
                      (req0["code"] as? Int) == 0,
                      let d = req0["data"] as? [String: Any] {
                vkey = extractQQVKey(d)
            } else {
                transportFail = true
            }
        }
        if vkey == nil {
            let res = await qqMusicu(module: "vkey.GetVkeyServer", method: "CgiGetVkey",
                                     param: vkeyParam, creds: creds, includeAuth: true)
            if let d = res.data { vkey = extractQQVKey(d) }
        }
        if let vkey {
            if qqVkeyCache.count > 64 { qqVkeyCache.removeAll() }
            qqVkeyCache[cacheKey] = (vkey, now)
        } else {
            qqVkeyCooldown[cacheKey] = now + (transportFail ? 300 : 3600)
        }
        return vkey
    }

    private func sendQQSegment(segment: PendingSegment, credentials: [String: String]) async -> SendOutcome {
        let allowance = 24 * 3600 - DurationReporterStorage.dailyReportedSeconds(for: .qq)
        guard segment.seconds > 0, allowance > 0 else { return .drop }
        let seconds = min(segment.seconds, allowance)
        guard let creds = deriveQQCreds(credentials) else { return .preSendFailed }
        await ensureQQQIMEI()

        // Session-expiry probe (expired sessions return code=0 on imusic_tj without crediting time).
        // 只有明确探测成功 (code == 0) 才继续上报，否则保留在本地待补报队列，避免官方未计入却虚增本地已上报时长。
        let probe = await qqMusicu(module: "music.soundPower.SoundPowerSvr", method: "QueryLevelDetailPage",
                                   param: [:], creds: creds, includeAuth: true)
        guard probe.code == 0 else { return .preSendFailed }

        guard let session = await ensureQQSession() else { return .preSendFailed }
        guard let identity = await resolveQQIdentity(segment: segment, creds: creds) else { return .preSendFailed }
        guard let vkey = await fetchQQVKey(songMid: segment.qqMid, mediaMid: identity.mediaMid, creds: creds) else {
            return .preSendFailed
        }

        let optime = Int64(Date().timeIntervalSince1970)
        let timekey = Self.md5Hex("\(optime)\(seconds)\(creds.musicID)gk2$Lh-&l4#!4iow", uppercase: true)
        let scene: [String: Any] = [
            "screen_on": 1, "app_in": 1, "app_time": seconds,
            "playpage_time": Int(Double(seconds) * 0.4),
            "tag_id": 10001, "tag_type": 15, "start_playtype": 0, "start_playtime": 0,
        ]
        let sceneBase64 = (try? JSONSerialization.data(withJSONObject: scene))?.base64EncodedString() ?? ""
        let q = qqQIMEI()
        let commPairs: [(String, String)] = [
            ("ct", "11"), ("cv", "14090008"), ("v", "14090008"),
            ("chid", "10003505"), ("tmeAppID", "qqmusic"),
            ("QIMEI", q.q16), ("QIMEI36", q.q36),
            ("OpenUDID", qqOpenUDID()), ("udid", qqOpenUDID()), ("OpenUDID2", qqOpenUDID()),
            ("aid", qqAndroidID()), ("os_ver", "10"), ("phonetype", "MI 6"),
            ("devicelevel", "29"), ("newdevicelevel", "29"), ("rom", qqROM()),
            ("guid", qqGUID()), ("qq", creds.musicID), ("authst", creds.authst),
            ("tmeLoginType", String(creds.loginType)),
            ("uid", session.uid), ("sid", session.sid),
        ]
        let artists = segment.artists.replacingOccurrences(of: " / ", with: ",")
        let attrs: [(String, String)] = [
            ("cmd", "1"), ("optime", String(optime)), ("nettype", "1030"),
            ("QQ", creds.musicID), ("uid", session.uid), ("os", "10"),
            ("model", "MI 6"), ("version", "14.9.0.8"), ("songtype", "1"),
            ("playtype", "5"), ("from", "8,"), ("openstore", "0"), ("crytype", "2"),
            ("paytype", "1"), ("hijackflag", "1001"), ("desktoplyric", "0"),
            ("playdevice", "0"), ("playlist_mode", "0"), ("outdev", "0"), ("url", "16"),
            ("playmode", "1"), ("repeat_times", "-1"), ("string25", "free"),
            ("string26", "n"), ("string29", "0"), ("supersound", "5"),
            ("cdn", ""), ("cdnip", ""), ("hasFirstBuffer", "3"), ("filetype", "4"),
            ("err", "0"), ("time2", "161"), ("issoftdecode", "1"),
            ("component_type", "-1"), ("wait_time", "325"), ("player_retry", "0"),
            ("audiotime", String(segment.duration * 1000)),
            ("timekey", timekey), ("co_singer", artists), ("vkey", vkey),
            ("time", String(seconds)), ("play_duration_mi", String(seconds * 1000)),
            ("errcode", ""), ("play_speed", "1.0"), ("vip_level", "69632"),
            ("audio_effect", "0:0"), ("string27", sceneBase64),
            ("songid", String(identity.songID)), ("singerid", "0"),
            ("fversion", "0"), ("buildver", "1"),
        ]
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\r\n<root>\r\n"
        for (k, v) in commPairs { xml += "    <\(k)>\(Self.xmlEscape(v))</\(k)>\r\n" }
        xml += "    <cid>228</cid>\r\n    <item"
        for (k, v) in attrs { xml += " \(k)=\"\(Self.xmlEscape(v))\"" }
        xml += "/>\r\n</root>"

        guard let url = URL(string: "https://stat6.y.qq.com/android/fcgi-bin/imusic_tj") else { return .drop }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        req.setValue("QQMusic 14090008(android 10)", forHTTPHeaderField: "User-Agent")
        req.setValue(creds.cookie, forHTTPHeaderField: "Cookie")
        req.httpBody = Self.gzipStored(Data(xml.utf8))

        let (data, status, err) = await Self.ephemeralRequest(.qq, req)
        guard err == nil, status == 200, let data, Self.parseQQReportCode(data) == 0 else {
            return .preSendFailed
        }
        if segment.first {
            _ = await qqMusicu(
                module: "music.musicasset.PlayRecentlyWrite",
                method: "ReportPlayRecentlyInfo",
                param: ["data": [[
                    "id": String(identity.songID),
                    "type": 2,
                    "lastTime": Int64(Date().timeIntervalSince1970),
                    "listenCnt": 1,
                    "auxillaryID": segment.qqMid,
                ]]],
                creds: creds,
                includeAuth: true
            )
        }
        return .accepted
    }

    // MARK: - 3. Qishui (PC 4.0.0 MCS applog + signed mcheck/action/played_media)

    private static let qishuiFixedDeviceID = "3515564171222387"
    private static let qishuiFixedInstallID = "3515564171226483"
    private static let qishuiPCUserAgent = "LunaPC/4.0.0(604844871)"
    private static let qishuiCronetUserAgent = "Cronet/TTNetVersion:992a646e 2026-06-12 QuicVersion:40cc763c 2025-07-01"
    private static let qishuiSignerURLKey = "antunes.dr.qishuiSignerURL"
    private static let qishuiSignerURLsKey = "antunes.dr.qishuiSignerURLs"
    private static let qishuiSignerTokenKey = "antunes.dr.qishuiSignerToken"
    private static let qishuiSignerFetchedAtKey = "antunes.dr.qishuiSignerURLFetchedAt"

    private static func qishuiBuiltInSignerToken() -> String {
        ["12a43d3b4a940156", "2721cf3070447090", "2954805fdf0cda29"].joined()
    }

    private func scheduleQishuiRetry(afterSeconds delay: Int64) {
        qishuiRetryTask?.cancel()
        qishuiRetryTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(1, delay)) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await DurationReporter.shared.flushPending(for: .qishui)
        }
    }

    private func qishuiDeviceID() -> String {
        let d = UserDefaults.standard
        if d.string(forKey: "antunes.dr.qishuiDeviceID") != Self.qishuiFixedDeviceID {
            d.set(Self.qishuiFixedDeviceID, forKey: "antunes.dr.qishuiDeviceID")
        }
        return Self.qishuiFixedDeviceID
    }

    private func qishuiInstallID() -> String {
        let d = UserDefaults.standard
        if d.string(forKey: "antunes.dr.qishuiInstallID") != Self.qishuiFixedInstallID {
            d.set(Self.qishuiFixedInstallID, forKey: "antunes.dr.qishuiInstallID")
        }
        return Self.qishuiFixedInstallID
    }

    private func qishuiLaunchDurationMS() -> Double {
        max(0, ProcessInfo.processInfo.systemUptime - qishuiLaunchUptime) * 1000.0 + 1000.0
    }

    private func qishuiNextReportCount() -> Int {
        qishuiReportCount += 1
        return qishuiReportCount
    }

    private func qishuiCommonQuery(deviceID: String) -> String {
        let installID = qishuiInstallID()
        let common: [String: String] = [
            "aid": "386088", "app_name": "luna_pc", "region": "cn",
            "geo_region": "cn", "os_region": "cn", "sim_region": "",
            "device_id": deviceID, "cdid": "", "iid": installID,
            "version_name": "4.0.0", "version_code": "40000000",
            "channel": "official", "build_mode": "master",
            "network_carrier": "", "ac": "wifi",
            "tz_name": TimeZone.current.identifier,
            "resolution": "", "device_platform": "windows",
            "device_type": "Windows", "os_version": "Windows 11 Home China",
            "fp": deviceID,
        ]
        return common.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        }.joined(separator: "&")
    }

    private func qishuiCookieHeader(_ credentials: [String: String]) -> String {
        var cookie = credentials["cookie"] ?? ""
        let sid = credentials["sessionid"] ?? ""
        if !sid.isEmpty && !cookie.contains("sessionid=") {
            cookie = cookie.isEmpty ? "sessionid=\(sid)" : "\(cookie); sessionid=\(sid)"
        }
        if !cookie.isEmpty && !cookie.contains("=") { cookie = "sessionid=\(cookie)" }
        return cookie
    }

    private static func qishuiResponseBodyOK(_ data: Data?) -> Bool {
        guard let data, !data.isEmpty,
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        for key in ["status_code", "code", "err_code"] {
            if let num = dict[key] as? NSNumber {
                if num.intValue != 0 { return false }
            } else if let str = dict[key] as? String, let val = Int(str) {
                if val != 0 { return false }
            }
        }
        return true
    }

    private func qishuiFillBuiltInTokenIfNeeded() -> Bool {
        let d = UserDefaults.standard
        if let existing = d.string(forKey: Self.qishuiSignerTokenKey), !existing.isEmpty {
            return false
        }
        d.set(Self.qishuiBuiltInSignerToken(), forKey: Self.qishuiSignerTokenKey)
        return true
    }

    private static func normalizeSignerURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty, host.contains("."),
              host != "localhost", !host.hasSuffix(".local"),
              url.user == nil, url.password == nil, url.port == nil,
              url.path.isEmpty || url.path == "/" else {
            return nil
        }
        return "https://\(host)"
    }

    private func qishuiSignerURLs() -> [String] {
        let d = UserDefaults.standard
        var urls: [String] = []
        if let saved = d.stringArray(forKey: Self.qishuiSignerURLsKey) {
            for item in saved {
                if let clean = Self.normalizeSignerURL(item), !urls.contains(clean) {
                    urls.append(clean)
                }
            }
        }
        if let single = d.string(forKey: Self.qishuiSignerURLKey),
           let clean = Self.normalizeSignerURL(single),
           !urls.contains(clean) {
            urls.append(clean)
        }
        return urls
    }

    private func saveQishuiSignerURLs(_ urls: [String]) {
        guard let first = urls.first else { return }
        let d = UserDefaults.standard
        d.set(urls, forKey: Self.qishuiSignerURLsKey)
        d.set(first, forKey: Self.qishuiSignerURLKey)
    }

    private func qishuiRefreshSignerConfig(force: Bool, overwriteToken: Bool) async -> Bool {
        let d = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        if !force && now - d.double(forKey: Self.qishuiSignerFetchedAtKey) < 600 {
            return qishuiFillBuiltInTokenIfNeeded()
        }
        d.set(now, forKey: Self.qishuiSignerFetchedAtKey)
        let ts = Int64(now)

        // 先取 main 最新 commit SHA，把不可变 SHA 路径的 raw / ghfast 源排到最前绕开 CDN 缓存。
        var commitSHA = ""
        if let shaURL = URL(string: "https://api.github.com/repos/AuqarX/coda-duration-tweak/commits/main?t=\(ts)") {
            var shaReq = URLRequest(url: shaURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            shaReq.setValue("application/vnd.github.sha", forHTTPHeaderField: "Accept")
            shaReq.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            shaReq.setValue("CodaDurationTweak", forHTTPHeaderField: "User-Agent")
            let (shaData, shaStatus, shaErr) = await Self.ephemeralRequest(.qishui, shaReq)
            if shaErr == nil, shaStatus == 200, let shaData, !shaData.isEmpty, shaData.count <= 128,
               let raw = String(data: shaData, encoding: .utf8) {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let hexSet = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
                if text.count == 40 && text.unicodeScalars.allSatisfy({ hexSet.contains($0) }) {
                    commitSHA = text.lowercased()
                }
            }
        }

        var sources: [String] = []
        if !commitSHA.isEmpty {
            sources.append("https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/\(commitSHA)/signer-url.txt")
            sources.append("https://ghfast.top/https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/\(commitSHA)/signer-url.txt")
        }
        sources.append("https://api.github.com/repos/AuqarX/coda-duration-tweak/contents/signer-url.txt?ref=main&t=\(ts)")
        sources.append("https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/main/signer-url.txt?t=\(ts)")
        sources.append("https://ghfast.top/https://raw.githubusercontent.com/AuqarX/coda-duration-tweak/main/signer-url.txt?t=\(ts)")

        let tokenSet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        var matchedURLs: [String] = []
        var matchedToken = ""
        for src in sources {
            guard let sourceURL = URL(string: src) else { continue }
            var req = URLRequest(url: sourceURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            req.setValue("CodaDurationTweak", forHTTPHeaderField: "User-Agent")
            if sourceURL.host?.lowercased() == "api.github.com" {
                req.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
            }
            let (data, status, err) = await Self.ephemeralRequest(.qishui, req)
            guard err == nil, status == 200, let data, !data.isEmpty, data.count <= 2048,
                  let text = String(data: data, encoding: .utf8) else { continue }
            let fields = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            var urls: [String] = []
            var tokenCandidate = ""
            for field in fields {
                if let clean = Self.normalizeSignerURL(field) {
                    if !urls.contains(clean) { urls.append(clean) }
                } else if tokenCandidate.isEmpty,
                          !field.contains("://"),
                          field.count >= 16, field.count <= 128,
                          field.unicodeScalars.allSatisfy({ tokenSet.contains($0) }) {
                    tokenCandidate = field
                }
            }
            guard !urls.isEmpty else { continue }
            matchedURLs = urls
            matchedToken = tokenCandidate
            break
        }

        guard !matchedURLs.isEmpty else {
            return qishuiFillBuiltInTokenIfNeeded()
        }
        var changed = false
        if qishuiSignerURLs() != matchedURLs {
            saveQishuiSignerURLs(matchedURLs)
            changed = true
        }
        if !matchedToken.isEmpty {
            let oldToken = d.string(forKey: Self.qishuiSignerTokenKey) ?? ""
            if matchedToken != oldToken && (overwriteToken || oldToken.isEmpty) {
                d.set(matchedToken, forKey: Self.qishuiSignerTokenKey)
                changed = true
            }
        }
        if qishuiFillBuiltInTokenIfNeeded() { changed = true }
        return changed
    }

    private func qishuiApplySignature(to request: inout URLRequest, bodyData: Data, allowRefresh: Bool, retried: Bool) async -> Bool {
        let d = UserDefaults.standard
        let bases = qishuiSignerURLs()
        let token = d.string(forKey: Self.qishuiSignerTokenKey) ?? ""
        if (bases.isEmpty || token.isEmpty), !retried, allowRefresh {
            _ = await qishuiRefreshSignerConfig(force: true, overwriteToken: false)
            return await qishuiApplySignature(to: &request, bodyData: bodyData, allowRefresh: allowRefresh, retried: true)
        }
        guard !bases.isEmpty, !token.isEmpty else { return false }
        let bodyStr = String(data: bodyData, encoding: .utf8) ?? ""
        let payload: [String: Any] = [
            "url": request.url?.absoluteString ?? "",
            "ua": request.value(forHTTPHeaderField: "User-Agent") ?? "",
            "body": bodyStr,
            "deviceId": qishuiDeviceID(),
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        let timeout: TimeInterval = allowRefresh ? 15 : 8

        for (index, rawBase) in bases.enumerated() {
            var base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasSuffix("/") { base.removeLast() }
            guard let signURL = URL(string: "\(base)/sign") else { continue }
            var signReq = URLRequest(url: signURL)
            signReq.httpMethod = "POST"
            signReq.timeoutInterval = timeout
            signReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            signReq.setValue(token, forHTTPHeaderField: "x-signer-token")
            signReq.httpBody = payloadData

            let (data, status, err) = await Self.ephemeralRequest(.qishui, signReq)
            let parsed = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let headers = parsed?["headers"] as? [String: Any]
            let helios = headers?["X-Helios"] as? String ?? ""
            let medusa = headers?["X-Medusa"] as? String ?? ""
            if err == nil, status == 200, !helios.isEmpty, !medusa.isEmpty, let headers {
                for (name, val) in headers {
                    if let strVal = val as? String, !strVal.isEmpty {
                        request.setValue(strVal, forHTTPHeaderField: name)
                    }
                }
                if index > 0 {
                    var reordered = [bases[index]]
                    for (j, item) in bases.enumerated() where j != index {
                        reordered.append(item)
                    }
                    saveQishuiSignerURLs(reordered)
                }
                return true
            }
        }
        if allowRefresh, !retried, await qishuiRefreshSignerConfig(force: true, overwriteToken: true) {
            return await qishuiApplySignature(to: &request, bodyData: bodyData, allowRefresh: allowRefresh, retried: true)
        }
        return false
    }

    private func sendQishuiSegment(segment: PendingSegment, credentials: [String: String]) async -> SendOutcome {
        let cookieHeader = qishuiCookieHeader(credentials)
        let userID = credentials["userid"] ?? credentials["user_id"] ?? ""
        guard !cookieHeader.isEmpty || !userID.isEmpty else { return .preSendFailed }

        let deviceID = qishuiDeviceID()
        let isPlaying = segment.kind != "duration" || !segment.final
        let custom: [String: Any] = [
            "pc_channel": "official", "scale_factor": 1.5,
            "readable_os_version": "10",
            "is_playing": isPlaying, "is_background": 0,
            "background_type": "foreground",
            "user_login_status": 1, "user_vip_status": 1,
            "network_type": "", "os_arch": "x64",
            "pc_channel_vip_buy_qualification": 1,
            "auto_startup": 0,
            "running_duration": Int64(qishuiLaunchDurationMS() / 1000.0),
        ]
        let customJSON = (try? JSONSerialization.data(withJSONObject: custom))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let body: [String: Any] = [
            "caller": "luna.desktop.client",
            "user": [
                "user_unique_id": deviceID, "user_type": 12,
                "user_id": userID,
                "user_is_auth": true, "user_is_login": true,
                "device_id": deviceID,
            ],
            "header": [
                "app_id": 386088, "app_channel": "master",
                "channel": "master", "pc_channel": "official",
                "app_version": "4.0.0", "os_name": "windows",
                "os_version": "10.0.22631",
                "resolution": "1707x1067",
                "custom": customJSON,
            ],
            "events": qishuiEvents(for: segment),
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: "https://mcs.zijieapi.com/v1/json") else { return .drop }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.qishuiCronetUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.md5Hex(bodyData, uppercase: true), forHTTPHeaderField: "X-SS-STUB")
        req.httpBody = bodyData

        let (_, status, err) = await Self.ephemeralRequest(.qishui, req)
        if let err { return Self.isConnectFailure(err) ? .preSendFailed : .drop }
        guard (200..<300).contains(status) else { return .drop }

        let query = qishuiCommonQuery(deviceID: deviceID)
        if segment.kind == "start" {
            if !cookieHeader.isEmpty,
               let rURL = URL(string: "https://api.qishui.com/luna/me/recently-played?\(query)"),
               let rData = try? JSONSerialization.data(withJSONObject: ["track_ids": [segment.qishuiTrackID]]) {
                var rReq = URLRequest(url: rURL)
                rReq.httpMethod = "POST"
                rReq.timeoutInterval = 20
                rReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                rReq.setValue(Self.qishuiPCUserAgent, forHTTPHeaderField: "User-Agent")
                rReq.setValue("https://www.qishui.com/", forHTTPHeaderField: "Referer")
                rReq.setValue(Self.md5Hex(rData, uppercase: true), forHTTPHeaderField: "X-SS-STUB")
                rReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                rReq.httpBody = rData
                _ = await Self.ephemeralRequest(.qishui, rReq)
            }
            // 开播前非阻塞 mcheck 试探（PC 4.0.0），失败直接跳过，不拖累主链路。
            if let mURL = URL(string: "https://api.qishui.com/luna/pc/mcheck?\(query)"),
               let mData = try? JSONSerialization.data(withJSONObject: [
                   "media_list": [[
                       "type": "track",
                       "id": segment.qishuiTrackID,
                       "play_count": ["600": 0, "3600": 0, "86400": 0],
                       "attr": ["duration": max(0, segment.duration) * 1000],
                   ]],
                   "scene": 1,
                   "scene_name": "track_reco",
                   "queue_type": "daily_mix",
               ]) {
                var mReq = URLRequest(url: mURL)
                mReq.httpMethod = "POST"
                mReq.timeoutInterval = 8
                mReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                mReq.setValue(Self.qishuiPCUserAgent, forHTTPHeaderField: "User-Agent")
                mReq.setValue("foreground", forHTTPHeaderField: "x-luna-background-type")
                mReq.setValue("0", forHTTPHeaderField: "x-luna-is-background-req")
                mReq.setValue("1", forHTTPHeaderField: "x-luna-is-local-user")
                mReq.setValue(Self.md5Hex(mData, uppercase: true), forHTTPHeaderField: "X-SS-STUB")
                if await qishuiApplySignature(to: &mReq, bodyData: mData, allowRefresh: false, retried: false) {
                    if !cookieHeader.isEmpty { mReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
                    mReq.httpBody = mData
                    _ = await Self.ephemeralRequest(.qishui, mReq)
                }
            }
            // 播放计数通道（签名必选，被拒或取签失败留待补）。
            guard let aURL = URL(string: "https://api.qishui.com/luna/pc/action?\(query)"),
                  let aData = try? JSONSerialization.data(withJSONObject: [
                      "actions": [[
                          "action_type": "play", "item_type": "track", "item_id": segment.qishuiTrackID,
                          "scene_name": "track_reco", "queue_type": "daily_mix", "sub_queue_type": "",
                          "is_collected": false, "need_report_feed": false,
                          "feed_request_id": "", "is_listen_video": false,
                      ]]
                  ]) else { return .preSendFailed }
            var aReq = URLRequest(url: aURL)
            aReq.httpMethod = "POST"
            aReq.timeoutInterval = 20
            aReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            aReq.setValue(Self.qishuiPCUserAgent, forHTTPHeaderField: "User-Agent")
            aReq.setValue(Self.md5Hex(aData, uppercase: true), forHTTPHeaderField: "X-SS-STUB")
            guard await qishuiApplySignature(to: &aReq, bodyData: aData, allowRefresh: true, retried: false) else {
                return .preSendFailed
            }
            if !cookieHeader.isEmpty { aReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
            aReq.httpBody = aData
            let (aRespData, aStatus, aErr) = await Self.ephemeralRequest(.qishui, aReq)
            if aErr != nil || !(200..<300).contains(aStatus) || !Self.qishuiResponseBodyOK(aRespData) {
                return .preSendFailed
            }
        } else if segment.kind == "duration" && segment.seconds > 0 {
            let cumulative = segment.cumulativeSeconds > 0 ? segment.cumulativeSeconds : segment.seconds
            if cumulative > 0 {
                guard let fURL = URL(string: "https://api.qishui.com/luna/pc/feed/song-tab?\(query)") else {
                    return .preSendFailed
                }
                let d = UserDefaults.standard
                let feedCount = d.integer(forKey: "antunes.dr.qishuiFeedCount") + 1
                d.set(feedCount, forKey: "antunes.dr.qishuiFeedCount")
                let feedBody: [String: Any] = [
                    "played_media": [[
                        "media_id": segment.qishuiTrackID,
                        "type": "track",
                        "media_type": "track",
                        "duration": segment.duration,
                        "played_mills": cumulative * 1000,
                    ]],
                    "is_first_request": false,
                    "is_did_first_request": false,
                    "feed_counts": ["mix_session_count": feedCount],
                ]
                guard let fData = try? JSONSerialization.data(withJSONObject: feedBody) else {
                    return .preSendFailed
                }
                var fReq = URLRequest(url: fURL)
                fReq.httpMethod = "POST"
                fReq.timeoutInterval = 20
                fReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                fReq.setValue(Self.qishuiPCUserAgent, forHTTPHeaderField: "User-Agent")
                fReq.setValue("foreground", forHTTPHeaderField: "x-luna-background-type")
                fReq.setValue("0", forHTTPHeaderField: "x-luna-is-background-req")
                fReq.setValue("1", forHTTPHeaderField: "x-luna-is-local-user")
                fReq.setValue(Self.md5Hex(fData, uppercase: true), forHTTPHeaderField: "X-SS-STUB")
                guard await qishuiApplySignature(to: &fReq, bodyData: fData, allowRefresh: true, retried: false) else {
                    return .preSendFailed
                }
                if !cookieHeader.isEmpty { fReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
                fReq.httpBody = fData
                let (fRespData, fStatus, fErr) = await Self.ephemeralRequest(.qishui, fReq)
                if fErr != nil || !(200..<300).contains(fStatus) || !Self.qishuiResponseBodyOK(fRespData) {
                    return .preSendFailed
                }
            }
        }
        return .accepted
    }

    private func qishuiMediaParams(trackID: String) -> [String: Any] {
        [
            "group_type": "track", "group_id": trackID,
            "media_type": "track", "scene_name": "track_reco",
            "page": "track_reco", "queue_type": "daily_mix",
            "is_red_collected": 0, "media_start_play_mode": "loop",
            "play_action_type": "next", "risk_result": 0,
            "is_preview": 0, "track_quality": "highest",
            "user_selected_quality": "highest",
        ]
    }

    private func qishuiEvents(for segment: PendingSegment) -> [[String: Any]] {
        let now = Int64(Date().timeIntervalSince1970)
        func makeEvent(_ name: String, params: [String: Any]) -> [String: Any] {
            var full = params
            if full["report_count"] == nil { full["report_count"] = qishuiNextReportCount() }
            if full["duration_from_launch"] == nil { full["duration_from_launch"] = qishuiLaunchDurationMS() }
            let json = (try? JSONSerialization.data(withJSONObject: full))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return ["event": name, "params": json, "time": now]
        }
        let base = qishuiMediaParams(trackID: segment.qishuiTrackID)
        if segment.kind == "start" {
            return [makeEvent("audio_play", params: base)]
        }
        if segment.kind == "progress" {
            var p = base
            p["type"] = "progressed"
            p["engine_version"] = "v4"
            p["enable_disk_cache"] = 1
            p["enable_player_precreate"] = 1
            p["session_id"] = qishuiSessionID
            p["extra_data"] = String(segment.progress)
            p["duration"] = max(0, segment.duration)
            return [makeEvent("player_metrics", params: p)]
        }
        let status = segment.completed ? "finished" : (segment.final ? "next" : "pause")
        let segmentMS = max(0, segment.seconds) * 1000
        let cumulativeSec = max(segment.cumulativeSeconds, max(0, segment.seconds))
        let playedMS = cumulativeSec * 1000
        let totalMS = max(Double(segment.duration) * 1000.0, 1.0)
        let pct = min(max(Double(playedMS) / totalMS, 0.0), 1.0)
        var over = base
        over["duration"] = playedMS
        over["duration_pct"] = pct
        over["audio_over_status"] = status
        var events = [makeEvent("audio_over", params: over)]
        if segment.final {
            var finish = base
            finish["duration"] = playedMS
            finish["duration_pct"] = pct
            finish["audio_finish_status"] = status
            finish["foreground_dur"] = playedMS
            finish["background_dur"] = 0
            finish["is_lyrics_move"] = 0
            finish["is_progress_bar_move"] = 0
            events.append(makeEvent("audio_finish", params: finish))
            var metric = base
            metric["type"] = "finish"
            metric["engine_version"] = "v4"
            metric["enable_disk_cache"] = 1
            metric["enable_player_precreate"] = 1
            metric["session_id"] = qishuiSessionID
            metric["cost"] = playedMS
            metric["duration"] = max(0, segment.duration)
            metric["extra_data"] = ""
            events.append(makeEvent("player_metrics", params: metric))
        }
        if segment.seconds > 0 {
            let nowMS = Int64(Date().timeIntervalSince1970 * 1000.0)
            events.append(makeEvent("usage_statistics", params: [
                "type": "tick",
                "datetime": String(nowMS),
                "foreground_duration": segmentMS,
                "background_duration": 0,
                "duration": segmentMS,
            ]))
        }
        return events
    }

    // MARK: - 4. Kugou (get_grade_info baseline + delta)

    private func sendKugouSegment(segment: PendingSegment, credentials: [String: String]) async -> SendOutcome {
        guard let token = credentials["token"], !token.isEmpty,
              let uidStr = credentials["userid"], let userid = Int64(uidStr), userid > 0 else {
            return .preSendFailed
        }
        let diffSec = Int64(segment.seconds)
        guard let query = await kugouGradeRequest(credentials: credentials, token: token, userid: userid,
                                                  report: false, dSec: 0, diffSec: 0),
              let queryData = query["data"] as? [String: Any],
              let baseline = (queryData["d_sec"] as? NSNumber)?.int64Value else {
            return .preSendFailed
        }
        guard let report = await kugouGradeRequest(credentials: credentials, token: token, userid: userid,
                                                   report: true, dSec: baseline + diffSec, diffSec: diffSec) else {
            return .preSendFailed
        }
        let status = (report["status"] as? NSNumber)?.intValue ?? 0
        let errorCode = (report["error_code"] as? NSNumber)?.intValue ?? -1
        return (status == 1 && errorCode == 0) ? .accepted : .drop
    }

    private func kugouGradeRequest(credentials: [String: String], token: String, userid: Int64,
                                   report: Bool, dSec: Int64, diffSec: Int64) async -> [String: Any]? {
        let mid = (credentials["mid"]?.isEmpty == false)
            ? credentials["mid"]!
            : DurationReporterStorage.persistedValue(forKey: "antunes.dr.kugouMid") {
                Self.randomHex(byteCount: 16, uppercase: false)
            }
        let uuid = (credentials["uuid"]?.isEmpty == false) ? credentials["uuid"]! : "-"
        let dfid = (credentials["dfid"]?.isEmpty == false) ? credentials["dfid"]! : "-"
        let clienttime = Int64(Date().timeIntervalSince1970)
        let key = Self.md5Hex("3116LnT6xpN3khm36zse0QzvmgTZ3waWdRSA10597\(clienttime)", uppercase: false)
        var body: [String: Any] = [
            "mid": mid, "type": 1, "uuid": uuid, "userid": userid,
            "appid": "3116", "clientver": "10597",
            "clienttime": clienttime, "key": key,
        ]
        let plain: String
        if report {
            let md5 = Self.md5Hex("\(dSec)\(diffSec)00", uppercase: false)
            plain = "{\"token\":\"\(token)\",\"md5\":\"\(md5)\"}"
            body["d_sec"] = dSec
            body["diff_sec"] = diffSec
            body["y_type"] = 0
            body["m_type"] = 0
        } else {
            plain = "{\"clienttime\":\(clienttime),\"userid\":\(userid)}"
        }
        guard let p = Self.kugouRSAEncryptHex(plain) else { return nil }
        body["p"] = p
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body),
              let encDfid = dfid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "http://userinfo.user.kugou.com/v2/get_grade_info?dfid=\(encDfid)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.httpBody = bodyData
        req.setValue("text/plain; charset=ISO-8859-1", forHTTPHeaderField: "Content-Type")
        req.setValue("Android15-1070-10597-201-0-get_user_grade_info-wifi", forHTTPHeaderField: "User-Agent")
        req.setValue(Self.randomHex(byteCount: 4, uppercase: false), forHTTPHeaderField: "KG-THash")
        req.setValue("1", forHTTPHeaderField: "KG-Rec")
        req.setValue("1", forHTTPHeaderField: "KG-RC")

        let (data, status, _) = await Self.ephemeralRequest(.kugou, req)
        guard status == 200, let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root
    }

    // MARK: - HTTP & Crypto Helpers

    private static func ephemeralRequest(_ platform: DurationReporter.Platform, _ request: URLRequest) async -> (Data?, Int, Error?) {
        // Check again after asynchronous lookups and before follow-up history writes.
        guard await DurationReporter.shared.isEnabled(for: platform) else { return (nil, 0, CancellationError()) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = request.timeoutInterval
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, resp) = try await session.data(for: request)
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0, nil)
        } catch {
            return (nil, 0, error)
        }
    }

    private static func isConnectFailure(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorSecureConnectionFailed,
            NSURLErrorCannotConnectToHost,
            NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
        ].contains(ns.code)
    }

    private static func stringVal(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &buf)
        return buf
    }

    private static func randomHex(byteCount: Int, uppercase: Bool) -> String {
        randomBytes(byteCount).map { String(format: uppercase ? "%02X" : "%02x", $0) }.joined()
    }

    private static func md5Hex(_ string: String, uppercase: Bool) -> String {
        md5Hex(Data(string.utf8), uppercase: uppercase)
    }

    private static func md5Hex(_ data: Data, uppercase: Bool) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: uppercase ? "%02X" : "%02x", $0) }.joined()
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func aes128CBCEncrypt(data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, kCCKeySizeAES128, ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count, outPtr.baseAddress, outCount, &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = moved
        return out
    }

    private static func rsa1024PKCS1Encrypt(data: Data, pubDER: Data) -> Data? {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        guard let pubKey = SecKeyCreateWithData(pubDER as CFData, attrs as CFDictionary, nil) else { return nil }
        return SecKeyCreateEncryptedData(pubKey, .rsaEncryptionPKCS1, data as CFData, nil) as Data?
    }

    private static func gzipStored(_ data: Data) -> Data {
        var out = Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0x03])
        var offset = 0
        repeat {
            let chunk = min(data.count - offset, 65535)
            let last = offset + chunk >= data.count
            out.append(last ? 0x01 : 0x00)
            let len = UInt16(chunk)
            let nlen = ~len
            out.append(UInt8(len & 0xFF)); out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(nlen & 0xFF)); out.append(UInt8((nlen >> 8) & 0xFF))
            if chunk > 0 { out.append(data[offset..<(offset + chunk)]) }
            offset += chunk
        } while offset < data.count

        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0)
            }
        }
        crc ^= 0xFFFF_FFFF
        var size = UInt32(data.count & 0xFFFF_FFFF)
        withUnsafeBytes(of: crc.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: size.littleEndian) { out.append(contentsOf: $0) }
        return out
    }

    private static func rawInflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var capacity = max(65536, data.count * 4)
        for _ in 0..<4 {
            var dst = Data(count: capacity)
            let written = dst.withUnsafeMutableBytes { dstPtr in
                data.withUnsafeBytes { srcPtr in
                    compression_decode_buffer(
                        dstPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                        srcPtr.bindMemory(to: UInt8.self).baseAddress!, data.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0 {
                dst.count = written
                return dst
            }
            capacity *= 4
        }
        return nil
    }

    private static func parseQQReportCode(_ data: Data) -> Int? {
        guard !data.isEmpty else { return nil }
        func jsonCode(_ d: Data?) -> Int? {
            guard let d, !d.isEmpty,
                  let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let num = root["code"] as? NSNumber else { return nil }
            return num.intValue
        }
        var start = 0
        while start < data.count && data[start] == 0 { start += 1 }
        let stripped = (start > 0 && start < data.count) ? Data(data[start...]) : data
        var candidates: [Data] = [data]
        if start > 0 { candidates.append(stripped) }
        if let braceIdx = stripped.firstIndex(of: UInt8(ascii: "{")) {
            candidates.append(Data(stripped[braceIdx...]))
        }
        for c in candidates { if let code = jsonCode(c) { return code } }
        if let code = jsonCode(rawInflate(stripped)) { return code }
        if stripped.count > 2, let code = jsonCode(rawInflate(Data(stripped[2...]))) { return code }
        return nil
    }

    // MARK: - NCBL Crypto (ChaCha20 + 256-bit RSA + Zstd Raw Frame)

    private static func readLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func appendLE16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF)); data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF)); data.append(UInt8((v >> 24) & 0xFF))
    }

    private static func chaCha20(key: [UInt8], counter: UInt32, nonce: [UInt8], data: [UInt8]) -> Data {
        func qr(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 16) | (s[d] >> 16)
            s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 12) | (s[b] >> 20)
            s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 8) | (s[d] >> 24)
            s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 7) | (s[b] >> 25)
        }
        var out = [UInt8](repeating: 0, count: data.count)
        var offset = 0
        while offset < data.count {
            let state: [UInt32] = [
                0x61707865, 0x3320646E, 0x79622D32, 0x6B206574,
                readLE32(key, 0), readLE32(key, 4), readLE32(key, 8), readLE32(key, 12),
                readLE32(key, 16), readLE32(key, 20), readLE32(key, 24), readLE32(key, 28),
                counter &+ UInt32(offset >> 6),
                readLE32(nonce, 0), readLE32(nonce, 4), readLE32(nonce, 8),
            ]
            var work = state
            for _ in 0..<10 {
                qr(&work, 0, 4, 8, 12); qr(&work, 1, 5, 9, 13); qr(&work, 2, 6, 10, 14); qr(&work, 3, 7, 11, 15)
                qr(&work, 0, 5, 10, 15); qr(&work, 1, 6, 11, 12); qr(&work, 2, 7, 8, 13); qr(&work, 3, 4, 9, 14)
            }
            let end = min(offset + 64, data.count)
            for i in offset..<end {
                let j = i - offset
                let word = work[j / 4] &+ state[j / 4]
                out[i] = data[i] ^ UInt8((word >> ((j % 4) * 8)) & 0xFF)
            }
            offset += 64
        }
        return Data(out)
    }

    private static func zstdRawFrame(_ data: Data) -> Data {
        func appendBlockHeader(_ out: inout Data, last: Bool, size: Int) {
            let h = UInt32(last ? 1 : 0) | (UInt32(size) << 3)
            out.append(UInt8(h & 0xFF)); out.append(UInt8((h >> 8) & 0xFF)); out.append(UInt8((h >> 16) & 0xFF))
        }
        var out = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0])
        appendLE32(&out, UInt32(data.count))
        if data.isEmpty {
            appendBlockHeader(&out, last: true, size: 0)
            return out
        }
        var offset = 0
        while offset < data.count {
            let end = min(offset + 131072, data.count)
            appendBlockHeader(&out, last: end == data.count, size: end - offset)
            out.append(data[offset..<end])
            offset = end
        }
        return out
    }

    // Generic fixed-width little-endian UInt32 limb modular exponentiation (supports 256-bit NCBL & 1024-bit Kugou).
    private static func bigModPow(baseBE: [UInt8], modulusBE: [UInt8], exponent: UInt32) -> [UInt8] {
        let byteLen = modulusBE.count
        let limbCount = byteLen / 4
        func fromBE(_ bytes: [UInt8]) -> [UInt32] {
            var limbs = [UInt32](repeating: 0, count: limbCount)
            for i in 0..<byteLen {
                limbs[i / 4] |= UInt32(bytes[byteLen - 1 - i]) << ((i % 4) * 8)
            }
            return limbs
        }
        func reduce(_ wide: [UInt32], _ mod: [UInt32]) -> [UInt32] {
            var rem = [UInt32](repeating: 0, count: limbCount + 1)
            let modExt = mod + [0]
            let totalBits = wide.count * 32
            for bit in stride(from: totalBits - 1, through: 0, by: -1) {
                var carry: UInt32 = 0
                for i in 0..<(limbCount + 1) {
                    let next = rem[i] >> 31
                    rem[i] = (rem[i] << 1) | carry
                    carry = next
                }
                if ((wide[bit / 32] >> (bit % 32)) & 1) != 0 { rem[0] |= 1 }
                var less = false
                for i in stride(from: limbCount, through: 0, by: -1) {
                    if rem[i] != modExt[i] { less = rem[i] < modExt[i]; break }
                }
                if !less {
                    var borrow: Int64 = 0
                    for i in 0..<(limbCount + 1) {
                        let diff = Int64(rem[i]) - Int64(modExt[i]) - borrow
                        if diff < 0 { rem[i] = UInt32(diff + 0x1_0000_0000); borrow = 1 }
                        else { rem[i] = UInt32(diff); borrow = 0 }
                    }
                }
            }
            return Array(rem[0..<limbCount])
        }
        func mulMod(_ a: [UInt32], _ b: [UInt32], _ mod: [UInt32]) -> [UInt32] {
            var prod = [UInt32](repeating: 0, count: limbCount * 2)
            for i in 0..<limbCount {
                var carry: UInt64 = 0
                for j in 0..<limbCount {
                    let sum = UInt64(prod[i + j]) + UInt64(a[i]) * UInt64(b[j]) + carry
                    prod[i + j] = UInt32(sum & 0xFFFF_FFFF)
                    carry = sum >> 32
                }
                prod[i + limbCount] = UInt32(carry)
            }
            return reduce(prod, mod)
        }

        let mod = fromBE(modulusBE)
        var base = reduce(fromBE(baseBE) + [UInt32](repeating: 0, count: limbCount), mod)
        var res = [UInt32](repeating: 0, count: limbCount)
        res[0] = 1
        var e = exponent
        while e > 0 {
            if (e & 1) != 0 { res = mulMod(res, base, mod) }
            e >>= 1
            if e > 0 { base = mulMod(base, base, mod) }
        }
        var out = [UInt8](repeating: 0, count: byteLen)
        for i in 0..<byteLen {
            out[byteLen - 1 - i] = UInt8((res[i / 4] >> ((i % 4) * 8)) & 0xFF)
        }
        return out
    }

    private static func ncblEncrypt(meta: Data, body: Data) -> Data {
        let ncblMod: [UInt8] = [
            0xFD, 0x90, 0xBD, 0x46, 0x6F, 0xF9, 0xBC, 0x8A,
            0x3F, 0xEC, 0x2F, 0xBC, 0xF2, 0x63, 0xB9, 0x0D,
            0x5C, 0x56, 0x48, 0x79, 0xFA, 0x5D, 0x7A, 0xAB,
            0x89, 0xB3, 0x1C, 0x1D, 0x5C, 0xB4, 0x13, 0x9D,
        ]
        var keyA = randomBytes(32)
        if keyA[0] >= 0xA3 { keyA[0] = 0xA2 }
        let keyB = bigModPow(baseBE: keyA, modulusBE: ncblMod, exponent: 65537)
        var uuid = randomBytes(16)
        uuid[6] = (uuid[6] & 0x0F) | 0x40
        uuid[8] = (uuid[8] & 0x3F) | 0x80
        let nonce = Array(uuid[0..<12])
        let counter = readLE32(uuid, 12) >> 2
        let baseSeq = UInt32(UInt16.random(in: 0...UInt16.max))

        let metaCipher = chaCha20(key: keyB, counter: counter, nonce: nonce, data: Array(meta))
        var metaBlock = Data()
        appendLE16(&metaBlock, 0x4343)
        appendLE16(&metaBlock, UInt16(metaCipher.count))
        metaBlock.append(metaCipher)
        let headerLen = UInt16(70 + metaBlock.count)

        let compressed = Array(zstdRawFrame(body))
        var trailing = Data()
        var seq = baseSeq
        var offset = 0
        while true {
            let end = min(offset + 0x8000, compressed.count)
            let slice = Array(compressed[offset..<end])
            let cipher = chaCha20(key: keyA, counter: counter, nonce: nonce, data: slice)
            appendLE16(&trailing, UInt16(cipher.count))
            appendLE32(&trailing, seq)
            trailing.append(cipher)
            seq += 1
            if compressed.isEmpty || end >= compressed.count { break }
            offset += 0x8000
        }
        let frameCount = seq - baseSeq

        var header = Data(count: 70)
        header.replaceSubrange(0..<4, with: Data("NCBL".utf8))
        header.replaceSubrange(4..<8, with: withUnsafeBytes(of: UInt32(3).littleEndian) { Data($0) })
        header.replaceSubrange(8..<10, with: withUnsafeBytes(of: headerLen.littleEndian) { Data($0) })
        header.replaceSubrange(10..<26, with: Data(uuid))
        header.replaceSubrange(26..<58, with: Data(keyB))
        header.replaceSubrange(58..<62, with: withUnsafeBytes(of: baseSeq.littleEndian) { Data($0) })
        header.replaceSubrange(62..<66, with: withUnsafeBytes(of: (baseSeq + frameCount - 1).littleEndian) { Data($0) })
        header.replaceSubrange(66..<70, with: withUnsafeBytes(of: UInt32(trailing.count).littleEndian) { Data($0) })

        var payload = Data()
        payload.append(header)
        payload.append(metaBlock)
        payload.append(trailing)
        return payload
    }

    private static func kugouRSAEncryptHex(_ plain: String) -> String? {
        let mod: [UInt8] = [
            0xC4,0x0A,0x2D,0x0D,0xA7,0x65,0x11,0xF3,0xBB,0x1C,0xC2,0xBB,0xD3,0xAF,0xBD,0x8B,
            0xEA,0x83,0xB4,0xD6,0xB0,0x5B,0x6C,0x13,0xEB,0x89,0x20,0xC5,0x3F,0x1A,0xF7,0x67,
            0x9B,0x32,0xBA,0x0D,0x0E,0xDB,0x84,0x32,0x40,0xEF,0x1B,0x83,0x6E,0xFE,0xD3,0xEE,
            0x24,0x07,0x34,0xC1,0x4C,0x13,0x99,0xFD,0x65,0x94,0xD1,0x6A,0xF2,0x2F,0x52,0x52,
            0x5D,0x14,0xD7,0x2E,0x01,0x55,0xC6,0xDC,0xC8,0x63,0x8D,0x4F,0x7B,0xB9,0x4F,0x3A,
            0x0B,0x1F,0x4C,0x29,0xF9,0x91,0x97,0x2F,0x2A,0x16,0x0A,0x25,0xEB,0x0A,0x9E,0x72,
            0x43,0x36,0xBE,0x7F,0x69,0xBB,0xD3,0x19,0xFF,0xAB,0x1C,0x6D,0xD8,0x47,0x0B,0x02,
            0x1D,0xC4,0x34,0xF3,0xFA,0xBA,0x89,0xF4,0xA2,0xA0,0x1B,0x33,0xBD,0xBD,0xD0,0x8B,
        ]
        let bytes = Array(plain.utf8)
        guard bytes.count <= 128 else { return nil }
        var padded = [UInt8](repeating: 0, count: 128)
        padded.replaceSubrange(0..<bytes.count, with: bytes)
        let cipher = bigModPow(baseBE: padded, modulusBE: mod, exponent: 65537)
        return cipher.map { String(format: "%02X", $0) }.joined()
    }
}
