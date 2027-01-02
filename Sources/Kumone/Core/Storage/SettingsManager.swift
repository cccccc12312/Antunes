import Combine
#if os(iOS)
import AVFAudio
#endif
import SwiftUI

enum ChorusDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case marker
    case region

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return String(localized: "关", bundle: AppLanguage.bundle)
        case .marker: return String(localized: "定位点", bundle: AppLanguage.bundle)
        case .region: return String(localized: "区域", bundle: AppLanguage.bundle)
        }
    }
}

/// 主歌词页的对齐方式：整行文字靠左 / 居中 / 靠右。
/// 默认 `left`，与加这个开关之前的表现一致。
enum LyricsAlignment: String, CaseIterable, Identifiable {
    case left
    case center
    case right

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left: return String(localized: "居左", bundle: AppLanguage.bundle)
        case .center: return String(localized: "居中", bundle: AppLanguage.bundle)
        case .right: return String(localized: "居右", bundle: AppLanguage.bundle)
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    var nsTextAlignment: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    /// 放大当前行时以哪一侧为基准，跟着对齐方式走才不会把行挤偏。
    var scaleAnchor: UnitPoint {
        switch self {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }
}

/// 音质档位。
enum AudioQuality: String, CaseIterable, Identifiable, Codable {
    case standard
    /// 历史值：旧版本存下的「较高」，现在归到极高。
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    /// 设置里可选的档位。`higher` 只作为旧存储值存在，不再出现在列表里。
    /// 各平台按官方实际可用音质展示：
    /// - 网易云：7 档（标准 ~ 超清母带）
    /// - QQ 音乐：6 档（标准 ~ 臻品母带 2.0）
    /// - 酷狗音乐：4 档（标准 / 极高 / 无损 / Hi-Res）
    /// - 汽水音乐：4 档（标准 / 极高 / 无损 / Hi-Res）
    /// - 波点音乐：3 档（标准 128k / 极高 320k / 无损 FLAC）
    static var selectable: [AudioQuality] { choices(for: Theme.activePlatform) }

    static func choices(for platform: MusicPlatform) -> [AudioQuality] {
        switch platform {
        case .netease:
            return [.standard, .exhigh, .lossless, .hires, .jyeffect, .sky, .jymaster]
        case .qq:
            return [.standard, .exhigh, .lossless, .hires, .sky, .jymaster]
        case .kugou, .qishui:
            return [.standard, .exhigh, .lossless, .hires]
        case .bodian:
            return [.standard, .exhigh, .lossless]
        case .spotify, .appleMusic:
            return [.standard, .exhigh, .lossless, .hires, .jyeffect, .sky, .jymaster]
        }
    }

    /// 等级身份：各平台对同一级的叫法不同（无损 = SQ，高解析 = Hi-Res），
    /// 本地文件按等级匹配，不按平台名字匹配。`higher` 是旧版本存下的「较高」。
    var matchingLevel: AudioQuality { self == .higher ? .exhigh : self }

    var qualityRank: Int {
        Self.allCases.firstIndex(of: self == .higher ? .exhigh : self) ?? 0
    }

    func atMost(in choices: [AudioQuality]) -> AudioQuality {
        choices.last(where: { $0.qualityRank <= qualityRank }) ?? .standard
    }

    /// 音质优先模式的档位阶梯：用户所选 → 逐档降到标准（不含历史值 `higher`）。
    static func descendingTiers(from quality: AudioQuality) -> [AudioQuality] {
        let chain: [AudioQuality] = [.standard, .exhigh, .lossless, .hires, .jyeffect, .sky, .jymaster]
        let wanted = quality.matchingLevel
        let index = chain.firstIndex(of: wanted) ?? 0
        return Array(chain[...index].reversed())
    }

    /// 旧值与跨平台档位收敛到当前平台实际支持的档位。
    var normalized: AudioQuality {
        let base = self == .higher ? .exhigh : self
        switch Theme.activePlatform {
        case .netease:
            return base
        case .qq:
            return base == .jyeffect ? .sky : base
        case .kugou, .qishui:
            return [.jyeffect, .sky, .jymaster].contains(base) ? .hires : base
        case .bodian:
            return [.hires, .jyeffect, .sky, .jymaster].contains(base) ? .lossless : base
        case .spotify, .appleMusic:
            return base
        }
    }

    /// 请求接口时填的 `level`，与网易云 `/song/enhance/player/url/v1` 的取值一致。
    var apiLevel: String { normalized.rawValue }

    /// 只有沉浸环绕声需要额外的 `immerseType`。
    var requiresImmersiveType: Bool { normalized == .sky }

    /// 标签档位：实测只能分辨到 Hi-Res。
    /// 臻品母带 / 全景声 / 臻品音质的物理文件本来就是 24bit/96kHz 的 FLAC，
    /// 和 Hi-Res 同分辨率，实测永远判不出「母带」；这时标签沿用声明档位，
    /// 否则下载列表和播放标签会把臻品母带 2.0 写成 Hi-Res。
    static func confirmedTier(measured: String?, declared: String) -> String {
        guard let declaredTier = AudioQuality(rawValue: declared) else { return measured ?? declared }
        guard let measured, let measuredTier = AudioQuality(rawValue: measured) else { return declared }
        if declaredTier.qualityRank > AudioQuality.hires.qualityRank,
           measuredTier.qualityRank >= AudioQuality.hires.qualityRank { return declared }
        return measured
    }

    /// 音质高低序（用于判断实际返回档位是否发生降档，以及收敛服务端码率推断上限）。
    var tierRank: Int {
        switch normalized {
        case .standard: return 0
        case .higher: return 1
        case .exhigh: return 2
        case .lossless: return 3
        case .hires: return 4
        case .jyeffect: return 5
        case .sky: return 6
        case .jymaster: return 7
        }
    }

    /// 各平台官方对同一档位的叫法。`nil` = 通用叫法（自定义音源没暴露平台时）。
    func title(for platform: MusicPlatform?) -> String {
        switch platform {
        case .qq:
            switch self {
            case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
            case .higher, .exhigh: return String(localized: "HQ 高品质", bundle: AppLanguage.bundle)
            case .lossless: return String(localized: "SQ 无损", bundle: AppLanguage.bundle)
            case .hires: return "Hi-Res"
            case .jyeffect: return String(localized: "臻品音质", bundle: AppLanguage.bundle)
            case .sky: return String(localized: "臻品全景声", bundle: AppLanguage.bundle)
            case .jymaster: return String(localized: "臻品母带 2.0", bundle: AppLanguage.bundle)
            }
        case .kugou:
            switch self {
            case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
            case .higher, .exhigh: return String(localized: "高品", bundle: AppLanguage.bundle)
            case .lossless: return String(localized: "无损", bundle: AppLanguage.bundle)
            case .hires: return "Hi-Res"
            case .jyeffect: return String(localized: "蝰蛇超清", bundle: AppLanguage.bundle)
            case .sky: return String(localized: "蝰蛇全景声", bundle: AppLanguage.bundle)
            case .jymaster: return String(localized: "蝰蛇母带", bundle: AppLanguage.bundle)
            }
        case .qishui, .bodian, .spotify, .appleMusic:
            switch self {
            case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
            case .higher, .exhigh: return String(localized: "极高", bundle: AppLanguage.bundle)
            case .lossless, .jyeffect, .sky, .jymaster: return String(localized: "无损", bundle: AppLanguage.bundle)
            case .hires: return "Hi-Res"
            }
        case .netease, nil:
            switch self {
            case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
            case .higher, .exhigh: return String(localized: "极高", bundle: AppLanguage.bundle)
            case .lossless: return String(localized: "无损", bundle: AppLanguage.bundle)
            case .hires: return "Hi-Res"
            case .jyeffect: return String(localized: "高清环绕声", bundle: AppLanguage.bundle)
            case .sky: return String(localized: "沉浸环绕声", bundle: AppLanguage.bundle)
            case .jymaster: return String(localized: "超清母带", bundle: AppLanguage.bundle)
            }
        }
    }

    /// 一个档位在多个候选平台下的叫法，去重后用「 / 」连起来：
    /// 自动模式可能落网易云也可能落 QQ，列表里就写成「超清母带 / 臻品母带 2.0」。
    static func label(for quality: AudioQuality, platforms: [MusicPlatform?]) -> String {
        let list = platforms.isEmpty ? [MusicPlatform?.none] : platforms
        var names: [String] = []
        for platform in list {
            let name = quality.title(for: platform)
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: " / ")
    }

    /// 多个候选平台的档位并集，按标准 → 母带的固定顺序排列。
    static func choices(for platforms: [MusicPlatform?]) -> [AudioQuality] {
        var tiers = Set<AudioQuality>()
        for platform in platforms {
            if let platform { tiers.formUnion(choices(for: platform)) } else { tiers.formUnion(allCases) }
        }
        return allCases.filter { tiers.contains($0) && $0 != .higher }
    }

    var displayName: String { title(for: Theme.activePlatform) }

    var badge: String {
        if Theme.isQQActive {
            switch self {
            case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
            case .higher, .exhigh: return "HQ"
            case .lossless: return "SQ"
            case .hires: return "Hi-Res"
            case .jyeffect, .sky: return String(localized: "全景声", bundle: AppLanguage.bundle)
            case .jymaster: return String(localized: "母带", bundle: AppLanguage.bundle)
            }
        }
        switch self {
        case .standard: return String(localized: "标准", bundle: AppLanguage.bundle)
        case .higher, .exhigh: return String(localized: "极高", bundle: AppLanguage.bundle)
        case .lossless: return String(localized: "无损", bundle: AppLanguage.bundle)
        case .hires: return String(localized: "高解析", bundle: AppLanguage.bundle)
        case .jyeffect: return String(localized: "环绕", bundle: AppLanguage.bundle)
        case .sky: return String(localized: "沉浸", bundle: AppLanguage.bundle)
        case .jymaster: return String(localized: "母带", bundle: AppLanguage.bundle)
        }
    }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统", bundle: AppLanguage.bundle)
        case .light: return String(localized: "浅色", bundle: AppLanguage.bundle)
        case .dark: return String(localized: "深色", bundle: AppLanguage.bundle)
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭", bundle: AppLanguage.bundle)
        case .romaji: return String(localized: "罗马音", bundle: AppLanguage.bundle)
        case .furigana: return String(localized: "汉字读音", bundle: AppLanguage.bundle)
        }
    }
}

public enum NowPlayingMode: String, CaseIterable, Identifiable {
    case vinyl
    case classic
    case immersive
    case minimal

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .vinyl: return String(localized: "黑胶模式", bundle: AppLanguage.bundle)
        case .classic: return String(localized: "经典模式", bundle: AppLanguage.bundle)
        case .immersive: return String(localized: "沉浸模式", bundle: AppLanguage.bundle)
        case .minimal: return String(localized: "简洁模式", bundle: AppLanguage.bundle)
        }
    }
}

/// Layout used by the full-width now-playing page — iPhone landscape and
/// iPad — where `NowPlayingMode`'s compact layouts no longer apply. Kept
/// separate so a phone in portrait can stay on 黑胶 while landscape opens on
/// a lyrics-first page.
public enum LandscapeNowPlayingStyle: String, CaseIterable, Identifiable {
    /// Artwork and transport on the left, lyrics on the right (the original
    /// full-width page).
    case classic
    /// Lyrics fill the page, with a small header and a floating transport
    /// capsule at the bottom.
    case immersive

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .classic: return String(localized: "经典双栏", bundle: AppLanguage.bundle)
        case .immersive: return String(localized: "沉浸歌词", bundle: AppLanguage.bundle)
        }
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        static let qualityWifi = "settings.audioQualityWifi"
        static let qualityCellular = "settings.audioQualityCellular"
        static let downloadQuality = "settings.downloadQuality"
        /// One-time marker: 1.1 split play/download quality and defaults both to
        /// lossless, so the old untouched `exhigh` default is not carried over.
        static let qualitySplit = "settings.qualitySplitToLossless"
        static let appearance = "settings.appearance"
        static let appLanguage = "settings.appLanguage"
        static let showHome = "settings.showHome"
        static let showFM = "settings.showFM"
        static let showLibrary = "settings.showLibrary"
        static let showExplore = "settings.showExplore"
        static let sectionLayoutMigrated = "settings.sectionLayoutMigrated"
        /// One-time migration: user requested default order for 我的音乐板块
        /// (liked,daily,recents,collections,downloads,cloud,rank) and 主页板块
        /// (home,explore,fm,search,library). Rollback: remove this key or reorder in Settings.
        static let sectionOrderV2Migrated = "settings.sectionOrderV2Migrated"
        static let localPlaylistsInLibraryMigrated = "settings.localPlaylistsInLibraryMigrated"
        static let showSearch = "settings.showSearch"
        static let searchAutoKeyboard = "settings.searchAutoKeyboard"
        static let keepPlayerScreenOn = "settings.keepPlayerScreenOn"
        static let landscapeAutoNowPlaying = "settings.landscapeAutoNowPlaying"
        static let preferLocal = "settings.preferLocal"
        static let durationReportEnabled = "settings.durationReportEnabled"
        static let durationReportNetease = "settings.durationReportNetease"
        static let durationReportQQ = "settings.durationReportQQ"
        static let durationReportQishui = "settings.durationReportQishui"
        static let durationReportKugou = "settings.durationReportKugou"
        static let preloadCount = "settings.preloadCount"
        static let preloadWifiOnly = "settings.preloadWifiOnly"
        #if os(iOS)
        static let force120Hz = "settings.force120Hz"
        #endif
        static let showLikedInCreated = "settings.showLikedInCreatedPlaylists"
        static let searchOnMigrated = "settings.searchOnMigratedV1"
        static let showLikedInCreatedMigrated = "settings.showLikedInCreatedMigrated"
        static let nowPlayingMode = "settings.nowPlayingMode"
        static let landscapeNowPlayingStyle = "settings.landscapeNowPlayingStyle"
        static let motionCoverEnabled = "player.motionCoverEnabled"
        static let miniPlayerProgressEnabled = "player.miniPlayerProgressEnabled"
        static let miniPlayerTrackButtonsEnabled = "player.miniPlayerTrackButtonsEnabled"
        static let miniPlayerLyricsEnabled = "player.miniPlayerLyricsEnabled"
        static let motionCoverAndSystemLyricsDefaultOnMigrated = "settings.motionCoverAndSystemLyricsDefaultOnMigrated"
        static let chorusRegionAndControlBarDefaultsMigrated = "settings.chorusRegionAndControlBarDefaultsMigrated"
        static let lockScreenArtworkEnabled = "player.lockScreenArtworkEnabled"
        #if os(iOS)
        static let systemPlayerLyricsEnabled = "player.systemPlayerLyricsEnabled"
        #endif
        static let appleMusicPlayerEnabled = "player.appleMusicPlayerEnabled"
        static let chorusDisplayMode = "player.chorusDisplayMode"
        static let playerBottomActions = "player.bottomActions"
        static let playerBottomLiquidButtons = "player.bottomLiquidButtons"
        static let openAlbumOnArtworkClick = "settings.openAlbumOnArtworkClick"
        static let showTranslation = "settings.showLyricsTranslation"
        static let lyricsSimplified = "settings.lyricsSimplified"
        static let musicHapticsEnabled = "settings.musicHapticsEnabled"
        static let musicHapticsMode = "settings.musicHapticsMode"
        static let musicHapticsIntensity = "settings.musicHapticsIntensity"
        static let showLyricsTimeLine = "settings.showLyricsTimeLine"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        static let uiFontScale = "settings.uiFontScale"
        static let lyricsScale = "settings.lyricsScale"
        static let lyricsAlignment = "settings.lyricsAlignment"
        static let hideTransportWhilePlaying = "settings.hideTransportWhilePlaying"
        static let lyricsFontName = "settings.lyricsFontName"
        static let lyricProgressFillEnabled = "settings.lyricProgressFillEnabled"
        static let lyricProgressFillOpacity = "settings.lyricProgressFillOpacity"
        static let resolveWatchdogSeconds = "settings.resolveWatchdogSeconds"
        static let lyricsFontDisplayName = "settings.lyricsFontDisplayName"
        static let playerCustomInk = "settings.playerCustomInk.v1"
        static let lyricsColor = "settings.lyricsColor"
        static let lyricsFlow = "settings.lyricsFlow"
        static let lyricsFlowFrom = "settings.lyricsFlowFrom"
        static let lyricsFlowTo = "settings.lyricsFlowTo"
        // 旧版本按外观存了两个颜色，读的时候还要认，避免升级后丢设置。
        static let lyricsColorLight = "settings.lyricsColorLight"
        static let lyricsColorDark = "settings.lyricsColorDark"
        static let lyricsFontFile = "settings.lyricsFontFile"
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        static let desktopLyrics = "settings.showDesktopLyrics"
        #if os(macOS)
        static let menuBarPlayer = "settings.showMenuBarPlayer"
        static let automix = "settings.automixEnabled"
        static let automixTransitions = "settings.automixTransitions"
        static let automixOrder = "settings.automixOrder"
        static let automixStems = "settings.automixStems"
        static let loudnessCompensation = "settings.loudnessCompensation"
        static let audioCacheLimit = "settings.audioCacheLimit"
        static let outputDevice = "settings.outputDeviceUID"
        #endif
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let allowConcurrentPlayback = "settings.allowConcurrentPlayback"
        static let autoResumeOnLaunch = "settings.autoResumeOnLaunch"
        static let autoResumeSkipsUserPause = "settings.autoResumeSkipsUserPause"
        /// 上一次退出时播放器是否正在播放：用来区分「用户主动暂停」与「被系统终止」。
        /// 只由播放器在落盘时写，不出现在设置界面。
        static let lastSessionWasPlaying = "player.lastSessionWasPlaying"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundOffMigrated = "settings.mainWindowAmbientBackgroundOffMigrated"
        static let coverStyleGradientMigrated = "settings.coverStyleGradientMigrated"
        static let coverStyleCoverFlowMigrated = "settings.coverStyleCoverFlowMigrated"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
        #if os(iOS)
        static let customProfileBios = "settings.customProfileBios"
        static let soundEffectPreset = "settings.soundEffectPreset"
        static let customEqualizerGains = "settings.customEqualizerGains"
        static let savedEqualizerPresets = "settings.savedEqualizerPresets"
        #endif
    }

    private var isCellularNetwork = false
    private var syncingAudioQuality = false
    private var networkQualityCancellable: AnyCancellable?

    /// Quality used when streaming (routed between Wi-Fi and cellular).
    @Published var audioQuality: AudioQuality {
        didSet {
            UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality)
            guard !syncingAudioQuality else { return }
            syncingAudioQuality = true
            defer { syncingAudioQuality = false }
            if isCellularNetwork {
                if audioQualityCellular != audioQuality { audioQualityCellular = audioQuality }
            } else {
                if audioQualityWifi != audioQuality { audioQualityWifi = audioQuality }
            }
        }
    }

    @Published var audioQualityWifi: AudioQuality {
        didSet {
            UserDefaults.standard.set(audioQualityWifi.rawValue, forKey: Keys.qualityWifi)
            guard !syncingAudioQuality, !isCellularNetwork, audioQuality != audioQualityWifi else { return }
            syncingAudioQuality = true
            defer { syncingAudioQuality = false }
            audioQuality = audioQualityWifi
        }
    }

    @Published var audioQualityCellular: AudioQuality {
        didSet {
            UserDefaults.standard.set(audioQualityCellular.rawValue, forKey: Keys.qualityCellular)
            guard !syncingAudioQuality, isCellularNetwork, audioQuality != audioQualityCellular else { return }
            syncingAudioQuality = true
            defer { syncingAudioQuality = false }
            audioQuality = audioQualityCellular
        }
    }

    private func syncActiveAudioQuality() {
        let target = isCellularNetwork ? audioQualityCellular : audioQualityWifi
        guard audioQuality != target else { return }
        syncingAudioQuality = true
        defer { syncingAudioQuality = false }
        audioQuality = target
    }

    /// Quality used when saving a track. Independent of playback: a lossless
    /// archive is worth the space even when streaming at a lower level.
    @Published var downloadQuality: AudioQuality {
        didSet { UserDefaults.standard.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    @Published var enableAudioCache: Bool {
        didSet { UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    @Published var showHome: Bool {
        didSet { UserDefaults.standard.set(showHome, forKey: Keys.showHome) }
    }

    @Published var showExplore: Bool {
        didSet { UserDefaults.standard.set(showExplore, forKey: Keys.showExplore) }
    }

    @Published var showSearch: Bool {
        didSet { UserDefaults.standard.set(showSearch, forKey: Keys.showSearch) }
    }

    @Published var preferLocal: Bool {
        didSet { UserDefaults.standard.set(preferLocal, forKey: Keys.preferLocal) }
    }

    @Published var durationReportEnabled: Bool {
        didSet {
            UserDefaults.standard.set(durationReportEnabled, forKey: Keys.durationReportEnabled)
            if oldValue != durationReportEnabled { DurationReporter.shared.settingsChanged(for: nil) }
        }
    }

    @Published var durationReportNetease: Bool {
        didSet {
            UserDefaults.standard.set(durationReportNetease, forKey: Keys.durationReportNetease)
            if oldValue != durationReportNetease { DurationReporter.shared.settingsChanged(for: .netease) }
        }
    }

    @Published var durationReportQQ: Bool {
        didSet {
            UserDefaults.standard.set(durationReportQQ, forKey: Keys.durationReportQQ)
            if oldValue != durationReportQQ { DurationReporter.shared.settingsChanged(for: .qq) }
        }
    }

    @Published var durationReportQishui: Bool {
        didSet {
            UserDefaults.standard.set(durationReportQishui, forKey: Keys.durationReportQishui)
            if oldValue != durationReportQishui { DurationReporter.shared.settingsChanged(for: .qishui) }
        }
    }

    @Published var durationReportKugou: Bool {
        didSet {
            UserDefaults.standard.set(durationReportKugou, forKey: Keys.durationReportKugou)
            if oldValue != durationReportKugou { DurationReporter.shared.settingsChanged(for: .kugou) }
        }
    }

    /// 提前预加载曲目数（1–10）：1 为默认行为（最后 20 秒加载下一首）；≥2 时提前全量缓存后续 N 首，切歌时自动补齐第 N 首。
    static let preloadCountRange: ClosedRange<Int> = 1...10
    @Published var preloadCount: Int {
        didSet {
            let clamped = min(max(preloadCount, Self.preloadCountRange.lowerBound), Self.preloadCountRange.upperBound)
            if clamped != preloadCount { preloadCount = clamped; return }
            UserDefaults.standard.set(preloadCount, forKey: Keys.preloadCount)
        }
    }

    /// 提前预加载仅在 Wi-Fi 下启用（默认开启）；使用移动数据时回落为默认 1 首（最后 20 秒）。
    @Published var preloadWifiOnly: Bool {
        didSet { UserDefaults.standard.set(preloadWifiOnly, forKey: Keys.preloadWifiOnly) }
    }

    @Published var searchAutoKeyboard: Bool {
        didSet { UserDefaults.standard.set(searchAutoKeyboard, forKey: Keys.searchAutoKeyboard) }
    }

    @Published var keepPlayerScreenOn: Bool {
        didSet { UserDefaults.standard.set(keepPlayerScreenOn, forKey: Keys.keepPlayerScreenOn) }
    }

    /// 横屏自动打开全屏播放页、转回竖屏自动关闭（默认关）。
    @Published var landscapeAutoNowPlaying: Bool {
        didSet { UserDefaults.standard.set(landscapeAutoNowPlaying, forKey: Keys.landscapeAutoNowPlaying) }
    }

    #if os(iOS)
    /// 强制 120 帧（ProMotion 设备前台锁高刷，默认关闭；后台/锁屏自动暂停不耗电）。
    @Published var force120Hz: Bool {
        didSet {
            UserDefaults.standard.set(force120Hz, forKey: Keys.force120Hz)
            HighRefreshRateController.shared.apply(enabled: force120Hz)
        }
    }
    #endif

    /// 仅在用户主动点击搜索按钮或切换到底栏「搜索」板块时递增，避免冷启动或返回页面时误弹出键盘。
    @Published private(set) var searchFocusRequestID: Int = 0
    private var consumedSearchFocusID = 0
    private var searchFocusDeadline: TimeInterval = 0

    // 请求属于这次点击，横竖屏重建搜索栏时不能再次消费。
    func consumeSearchFocusRequest() -> Int? {
        guard searchAutoKeyboard, searchFocusRequestID != consumedSearchFocusID,
              ProcessInfo.processInfo.systemUptime <= searchFocusDeadline else { return nil }
        consumedSearchFocusID = searchFocusRequestID
        return consumedSearchFocusID
    }

    func cancelPendingSearchFocus() {
        searchFocusDeadline = 0
    }

    func isCurrentSearchFocus(_ id: Int) -> Bool {
        id == searchFocusRequestID && searchAutoKeyboard && ProcessInfo.processInfo.systemUptime <= searchFocusDeadline
    }

    func requestSearchKeyboardFocus() {
        guard searchAutoKeyboard else { return }
        searchFocusDeadline = ProcessInfo.processInfo.systemUptime + 1
        searchFocusRequestID &+= 1
    }

    /// 漫游板块。和其他板块一样可以在设置里关掉；全关时底栏退回「我的」。
    @Published var showFM: Bool {
        didSet { UserDefaults.standard.set(showFM, forKey: Keys.showFM) }
    }

    @Published var showLibrary: Bool {
        didSet { UserDefaults.standard.set(showLibrary, forKey: Keys.showLibrary) }
    }

    /// 「我喜欢的音乐」是否也算进「创建的歌单」（默认不算，与安卓端一致）。
    @Published var showLikedInCreated: Bool {
        didSet { UserDefaults.standard.set(showLikedInCreated, forKey: Keys.showLikedInCreated) }
    }

    var homeSectionVisibility: [Bool] { [showHome, showExplore, showFM, showSearch, showLibrary] }
    var onlyLibrarySection: Bool { !homeSectionVisibility.contains(true) }
    /// 其它四个板块是否全关。「我的」只有在它们全关时才允许关闭。
    var otherSectionsAllOff: Bool { !showHome && !showExplore && !showFM && !showSearch }
    var anySectionEnabled: Bool { showHome || showExplore || showFM || showSearch || showLibrary }

    @Published var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }

    @Published var appLanguage: AppLanguage {
        didSet {
            UserDefaults.standard.set(appLanguage.rawValue, forKey: Keys.appLanguage)
            AppLanguage.applySystemPreference(appLanguage)
        }
    }

    var resolvedLocale: Locale { appLanguage.locale }

    #if os(iOS)
    // iOS 只保留沉浸布局，旧模式键会在启动时清除。
    let nowPlayingMode: NowPlayingMode = .immersive
    let landscapeNowPlayingStyle: LandscapeNowPlayingStyle = .immersive
    #else
    @Published var nowPlayingMode: NowPlayingMode {
        didSet { UserDefaults.standard.set(nowPlayingMode.rawValue, forKey: Keys.nowPlayingMode) }
    }

    @Published var landscapeNowPlayingStyle: LandscapeNowPlayingStyle {
        didSet {
            UserDefaults.standard.set(
                landscapeNowPlayingStyle.rawValue, forKey: Keys.landscapeNowPlayingStyle
            )
        }
    }

    #endif

    @Published var openAlbumOnArtworkClick: Bool {
        didSet { UserDefaults.standard.set(openAlbumOnArtworkClick, forKey: Keys.openAlbumOnArtworkClick) }
    }

    @Published var showLyricsTranslation: Bool {
        didSet { UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// 歌词转为简体（默认开启）：繁体中文歌词与翻译显示为简体，日/韩语歌词保持原样。
    @Published var lyricsSimplified: Bool {
        didSet { UserDefaults.standard.set(lyricsSimplified, forKey: Keys.lyricsSimplified) }
    }

    #if os(iOS)
    /// 音乐触感（实验性，仅 iPhone，默认关闭）。
    @Published var musicHapticsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(musicHapticsEnabled, forKey: Keys.musicHapticsEnabled)
            MusicHapticsEngine.shared.syncWithSettings()
        }
    }

    @Published var musicHapticsMode: MusicHapticsMode {
        didSet { UserDefaults.standard.set(musicHapticsMode.rawValue, forKey: Keys.musicHapticsMode) }
    }

    @Published var musicHapticsIntensity: MusicHapticsIntensity {
        didSet { UserDefaults.standard.set(musicHapticsIntensity.rawValue, forKey: Keys.musicHapticsIntensity) }
    }
    #endif

    /// Check for updates on launch. When off, no update sheet appears
    /// automatically; the user can still check manually (#42).
    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting: the service's own timing when the
    /// song has verbatim (yrc) lyrics, else the line's time spread across its
    /// characters.
    @Published var verbatimLyrics: Bool {
        didSet { UserDefaults.standard.set(verbatimLyrics, forKey: Keys.verbatimLyrics) }
    }

    /// 歌词字体：用户导入的 PostScript 名，空串表示系统字体。
    /// 真正的注册与取字体在 `LyricFont`，这里只存选择。
    @Published var lyricsFontName: String {
        didSet {
            UserDefaults.standard.set(lyricsFontName, forKey: Keys.lyricsFontName)
        }
    }

    /// 自定义歌词颜色：十六进制 `#RRGGBB` 或 `#RRGGBBAA`，空串表示跟随系统（主色）。
    /// 只有一套色，亮色/深色不再分开——同一句歌词在两套外观下用同一个颜色。
    @Published var lyricsColor: String {
        didSet { UserDefaults.standard.set(lyricsColor, forKey: Keys.lyricsColor) }
    }

    /// 生效的歌词颜色；没自定义过就是 nil，交给调用方用自己的默认色。
    /// 旧版本按外观分别存过，这里把两份里任意一份迁过来，升级不丢设置。
    var lyricInk: Color? { LyricColor.color(hex: lyricsColor) }

    @Published var playerCustomInk: Bool {
        didSet { UserDefaults.standard.set(playerCustomInk, forKey: Keys.playerCustomInk) }
    }
    var usesWhitePlayerLyrics: Bool {
        #if os(iOS)
        !playerCustomInk
        #else
        false
        #endif
    }
    var playerFlowInk: Bool { !usesWhitePlayerLyrics && lyricsFlowEnabled }

    /// 流光字体：按「播放器上看得见的第一句 → 最后一句」把起始色渐变到末尾色。
    /// 开启后优先级高于上面的单色歌词。
    @Published var lyricsFlowEnabled: Bool {
        didSet { UserDefaults.standard.set(lyricsFlowEnabled, forKey: Keys.lyricsFlow) }
    }
    @Published var lyricsFlowFrom: String {
        didSet { UserDefaults.standard.set(lyricsFlowFrom, forKey: Keys.lyricsFlowFrom) }
    }
    @Published var lyricsFlowTo: String {
        didSet { UserDefaults.standard.set(lyricsFlowTo, forKey: Keys.lyricsFlowTo) }
    }
    /// 滑动歌词时在基准线上显示对应时间与快速跳转播放按钮（默认关闭）。
    @Published var showLyricsTimeLine: Bool {
        didSet { UserDefaults.standard.set(showLyricsTimeLine, forKey: Keys.showLyricsTimeLine) }
    }

    static let defaultFlowFrom = "#FF8A5B"
    static let defaultFlowTo = "#7B61FF"

    var flowFromColor: Color {
        LyricColor.color(hex: lyricsFlowFrom) ?? LyricColor.color(hex: Self.defaultFlowFrom) ?? .orange
    }
    var flowToColor: Color {
        LyricColor.color(hex: lyricsFlowTo) ?? LyricColor.color(hex: Self.defaultFlowTo) ?? .purple
    }
    var flowRamp: LyricFlowRamp {
        LyricFlowRamp(
            from: LyricColor.rgba(hex: lyricsFlowFrom) ?? LyricColor.rgba(hex: Self.defaultFlowFrom)
                ?? (1, 0.54, 0.36, 1),
            to: LyricColor.rgba(hex: lyricsFlowTo) ?? LyricColor.rgba(hex: Self.defaultFlowTo)
                ?? (0.48, 0.38, 1, 1)
        )
    }

    /// 起止色按 e（0…1）插值的 RGB；透明通道跟着端点走。
    func flowColor(at t: Double) -> Color {
        flowRamp.color(at: t)
    }

    static let uiFontScaleRange: ClosedRange<Double> = 0.85...1.35
    @Published var uiFontScale: Double {
        didSet {
            let clamped = min(max(uiFontScale, Self.uiFontScaleRange.lowerBound), Self.uiFontScaleRange.upperBound)
            if clamped != uiFontScale { uiFontScale = clamped; return }
            UserDefaults.standard.set(uiFontScale, forKey: Keys.uiFontScale)
        }
    }

    var uiDynamicTypeSize: DynamicTypeSize {
        switch uiFontScale {
        case ..<0.90: return .small
        case ..<0.97: return .medium
        case ..<1.05: return .large
        case ..<1.13: return .xLarge
        case ..<1.22: return .xxLarge
        case ..<1.30: return .xxxLarge
        default: return .accessibility1
        }
    }

    @Published var motionCoverEnabled: Bool {
        didSet { UserDefaults.standard.set(motionCoverEnabled, forKey: Keys.motionCoverEnabled) }
    }

    @Published var miniPlayerProgressEnabled: Bool {
        didSet { UserDefaults.standard.set(miniPlayerProgressEnabled, forKey: Keys.miniPlayerProgressEnabled) }
    }

    @Published var miniPlayerTrackButtonsEnabled: Bool {
        didSet { UserDefaults.standard.set(miniPlayerTrackButtonsEnabled, forKey: Keys.miniPlayerTrackButtonsEnabled) }
    }

    @Published var miniPlayerLyricsEnabled: Bool {
        didSet { UserDefaults.standard.set(miniPlayerLyricsEnabled, forKey: Keys.miniPlayerLyricsEnabled) }
    }

    /// iOS 26+ 锁屏全屏封面：用本机生成的 3:4 静态封面视频作为动态插图。
    @Published var lockScreenArtworkEnabled: Bool {
        didSet { UserDefaults.standard.set(lockScreenArtworkEnabled, forKey: Keys.lockScreenArtworkEnabled) }
    }

    #if os(iOS)
    @Published var systemPlayerLyricsEnabled: Bool {
        didSet { UserDefaults.standard.set(systemPlayerLyricsEnabled, forKey: Keys.systemPlayerLyricsEnabled) }
    }
    #endif

    @Published var appleMusicPlayerEnabled: Bool {
        didSet { UserDefaults.standard.set(appleMusicPlayerEnabled, forKey: Keys.appleMusicPlayerEnabled) }
    }
    @Published var chorusDisplayMode: ChorusDisplayMode {
        didSet { UserDefaults.standard.set(chorusDisplayMode.rawValue, forKey: Keys.chorusDisplayMode) }
    }
    @Published var playerBottomActions: [PlayerBottomAction] {
        didSet {
            let normalized = PlayerBottomAction.normalize(playerBottomActions.map(\.rawValue))
            if normalized != playerBottomActions {
                playerBottomActions = normalized
                return
            }
            UserDefaults.standard.set(normalized.map(\.rawValue), forKey: Keys.playerBottomActions)
        }
    }
    @Published var playerBottomLiquidButtons: Bool {
        didSet { UserDefaults.standard.set(playerBottomLiquidButtons, forKey: Keys.playerBottomLiquidButtons) }
    }

    /// 歌词字号倍率。1 是设计基准，拖动条在 `lyricsScaleRange` 内无级调整。
    static let lyricsScaleRange: ClosedRange<Double> = 0.7...1.6
    @Published var lyricsScale: Double {
        didSet {
            let clamped = min(max(lyricsScale, Self.lyricsScaleRange.lowerBound), Self.lyricsScaleRange.upperBound)
            if clamped != lyricsScale { lyricsScale = clamped; return }
            UserDefaults.standard.set(lyricsScale, forKey: Keys.lyricsScale)
        }
    }

    /// 主歌词页的对齐方式。只影响歌词行本身，底栏歌词另由 `lyricBarAlignment` 控制。
    @Published var lyricsAlignment: LyricsAlignment {
        didSet { UserDefaults.standard.set(lyricsAlignment.rawValue, forKey: Keys.lyricsAlignment) }
    }

    /// 「播放时收起操控栏」：开着的时候，歌词页自然播放中把上一首/播放/下一首那排收起来，
    /// 一有操作（点歌词、切歌、暂停）就重新出现；关着就永远常驻。默认关。
    /// 进度填充强度（主题色不透明度）：歌词胶囊与播放控制条进度条共用同一逻辑。
    /// 歌词填充默认开、16%；强度 5%–80%，可在设置「播放控制条」里统一调。
    static let lyricProgressFillOpacityRange: ClosedRange<Double> = 0.05...0.80
    @Published var lyricProgressFillEnabled: Bool {
        didSet { UserDefaults.standard.set(lyricProgressFillEnabled, forKey: Keys.lyricProgressFillEnabled) }
    }
    @Published var lyricProgressFillOpacity: Double {
        didSet {
            let clamped = min(max(lyricProgressFillOpacity, Self.lyricProgressFillOpacityRange.lowerBound),
                              Self.lyricProgressFillOpacityRange.upperBound)
            if clamped != lyricProgressFillOpacity { lyricProgressFillOpacity = clamped; return }
            UserDefaults.standard.set(lyricProgressFillOpacity, forKey: Keys.lyricProgressFillOpacity)
        }
    }

    /// 无源曲看门狗：切歌后等待出声的秒数，超时弹提示并自动跳下一首。
    /// 默认 10 秒，可在设置里调（5–30 秒）。
    static let resolveWatchdogSecondsRange: ClosedRange<Double> = 5...30
    @Published var resolveWatchdogSeconds: Double {
        didSet {
            let clamped = min(max(resolveWatchdogSeconds, Self.resolveWatchdogSecondsRange.lowerBound),
                              Self.resolveWatchdogSecondsRange.upperBound)
            if clamped != resolveWatchdogSeconds { resolveWatchdogSeconds = clamped; return }
            UserDefaults.standard.set(resolveWatchdogSeconds, forKey: Keys.resolveWatchdogSeconds)
        }
    }

    @Published var hideTransportWhilePlaying: Bool {
        didSet { UserDefaults.standard.set(hideTransportWhilePlaying, forKey: Keys.hideTransportWhilePlaying) }
    }

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }

    #if os(iOS)
    @Published private(set) var allowConcurrentPlayback: Bool

    func setConcurrentPlayback(_ enabled: Bool) {
        guard enabled != allowConcurrentPlayback else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default,
                options: enabled ? [.mixWithOthers] : [])
            allowConcurrentPlayback = enabled
            UserDefaults.standard.set(enabled, forKey: Keys.allowConcurrentPlayback)
        } catch {
            // 系统拒绝切换时保留上次生效的选项。
            return
        }
    }
    #endif

    /// 冷启动后自动接着播上一次被终止时的曲目与进度。默认关闭：
    /// 一打开 App 就出声是会影响别人的行为，得用户自己在设置里打开。
    @Published var platformColors = UserDefaults.standard.object(forKey: "settings.platformColors") as? Bool ?? true {
        didSet { UserDefaults.standard.set(platformColors, forKey: "settings.platformColors") }
    }

    /// 自定义主题色（`#RRGGBB`），空串 = 未选颜色。开关开且非空时
    /// 覆盖平台色与黑白单色，优先级见 Theme.customAccentComponents。
    /// Theme 直接读同一个 UserDefaults key（Theme.customAccentStorageKey），
    /// 本属性只负责 @Published 触发界面刷新与落盘。
    @Published var customThemeColorHex = UserDefaults.standard.string(forKey: Theme.customAccentStorageKey) ?? "" {
        didSet {
            if customThemeColorHex.isEmpty {
                UserDefaults.standard.removeObject(forKey: Theme.customAccentStorageKey)
            } else {
                UserDefaults.standard.set(customThemeColorHex, forKey: Theme.customAccentStorageKey)
            }
        }
    }

    /// 自定义主题色开关：关时回到平台色/黑白逻辑，已选颜色保留。
    /// 旧存档默认：已选过自定义色则开，否则关（见 Theme.customAccentEnabled）。
    @Published var customThemeColorEnabled = Theme.customAccentEnabled {
        didSet { UserDefaults.standard.set(customThemeColorEnabled, forKey: Theme.customAccentEnabledStorageKey) }
    }

    @Published var autoResumeOnLaunch: Bool {
        didSet { UserDefaults.standard.set(autoResumeOnLaunch, forKey: Keys.autoResumeOnLaunch) }
    }

    /// 上一次是用户自己按了暂停（而不是被系统/崩溃终止）时，冷启动不续播。
    @Published var autoResumeSkipsUserPause: Bool {
        didSet { UserDefaults.standard.set(autoResumeSkipsUserPause, forKey: Keys.autoResumeSkipsUserPause) }
    }

    /// 上一次落盘时播放器是否在放。仅播放器读写。
    @Published var lastSessionWasPlaying: Bool {
        didSet { UserDefaults.standard.set(lastSessionWasPlaying, forKey: Keys.lastSessionWasPlaying) }
    }
    #if os(macOS)

    /// The AutoMix master switch. Off means no per-track analysis at all, and
    /// every sub-setting below is inert. Opt-in: AutoMix costs CPU (analysis),
    /// sometimes network (the order's candidates) and sometimes GPU (stems),
    /// so it does not turn itself on. macOS-only for now (spec §7).
    @Published var automixEnabled: Bool {
        didSet { UserDefaults.standard.set(automixEnabled, forKey: Keys.automix) }
    }

    /// Beat-matched / crossfaded hand-overs between queue tracks. Off still
    /// gives gapless playback, and off is *only* a statement about the seam:
    /// analysis still runs when another sub-setting below wants it.
    @Published var automixTransitionsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(automixTransitionsEnabled,
                                      forKey: Keys.automixTransitions)
        }
    }

    /// The `.autoMix` queue order — reorder the queue by how well the seams
    /// come out. It scores candidates, which means downloading tracks the
    /// listener has not asked for yet, so it is off by default even under an
    /// AutoMix that is on.
    @Published var automixOrderEnabled: Bool {
        didSet { UserDefaults.standard.set(automixOrderEnabled, forKey: Keys.automixOrder) }
    }

    /// Let a hand-over separate stems on the GPU. Real money in heat and
    /// battery, and it needs a model on disk, so it is opt-in on top of
    /// opt-in; without it every gesture plays its whole-mix form.
    @Published var automixStemsEnabled: Bool {
        didSet { UserDefaults.standard.set(automixStemsEnabled, forKey: Keys.automixStems) }
    }

    /// Even out mastering loudness differences between songs, so the next
    /// track does not arrive several dB louder. Needs AutoMix's per-track
    /// analysis, so it is inert while AutoMix is off.
    @Published var loudnessCompensationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(loudnessCompensationEnabled,
                                      forKey: Keys.loudnessCompensation)
        }
    }

    /// Audio cache LRU limit in bytes; 0 = unlimited. AudioCache reads the
    /// same defaults key at startup and receives changes from here.
    @Published var audioCacheLimit: Int64 {
        didSet {
            UserDefaults.standard.set(audioCacheLimit, forKey: Keys.audioCacheLimit)
            Task { await EngineAudioCache.shared.setLimitBytes(audioCacheLimit) }
        }
    }

    /// CoreAudio UID of the chosen output device; "" follows the system
    /// default. UID rather than the numeric AudioDeviceID, which is not
    /// stable across launches. Written by `AudioOutputController`.
    @Published var outputDeviceUID: String {
        didSet { UserDefaults.standard.set(outputDeviceUID, forKey: Keys.outputDevice) }
    }
    #endif

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    #if os(macOS)
    /// Default song-cache ceiling, shared with `AudioCache` so the two cannot
    /// disagree about what "unset" means.
    nonisolated static let defaultAudioCacheLimit: Int64 = 2_147_483_648  // 2 GB
    #endif

    /// Artwork-tinted overlay on the main app interface.
    @Published var showMainWindowAmbientBackground: Bool {
        didSet {
            UserDefaults.standard.set(
                showMainWindowAmbientBackground,
                forKey: Keys.mainWindowAmbientBackground
            )
        }
    }

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }

    #if os(iOS)
    @Published private var customProfileBios: [String: String] {
        didSet { UserDefaults.standard.set(customProfileBios, forKey: Keys.customProfileBios) }
    }

    func customProfileBio(for userID: Int) -> String {
        customProfileBio(forKey: String(userID))
    }

    func customProfileBio(forKey key: String) -> String {
        customProfileBios[key] ?? ""
    }

    func setCustomProfileBio(_ bio: String, for userID: Int) {
        setCustomProfileBio(bio, forKey: String(userID))
    }

    func setCustomProfileBio(_ bio: String, forKey key: String) {
        let custom = bio.trimmingCharacters(in: .whitespacesAndNewlines)
        if custom.isEmpty {
            customProfileBios.removeValue(forKey: key)
        } else {
            customProfileBios[key] = custom
        }
    }

    func displayedProfileBio(for profile: UserProfile) -> String? {
        let custom = customProfileBio(for: profile.userId)
        return custom.isEmpty ? profile.signature : custom
    }

    func displayedMembershipProfileBio(forKey key: String, vipBadge: String) -> String {
        let custom = customProfileBio(forKey: key)
        return custom.isEmpty ? vipBadge : custom
    }

    func displayedQQProfileBio(uin: String, vipBadge: String) -> String {
        let fallback = vipBadge.isEmpty ? "普通会员" : vipBadge
        return uin.isEmpty ? fallback : displayedMembershipProfileBio(forKey: "qq:\(uin)", vipBadge: fallback)
    }

    // MARK: - Per-Account Section Management Persistence
    private var activeSectionAccountKey: String = ""
    private var isApplyingSectionSnapshot = false
    private var sectionDefaultsObserver: NSObjectProtocol?
    private static let accountSectionsKey = "settings.accountSections.v1"
    private static let importedDefaultSectionsKey = "settings.importedDefaultSections.v1"
    private static let lastActiveSectionAccountKey = "settings.lastActiveSectionAccountKey.v1"
    private static let sectionUserDefaultsKeys: [String] = [
        "tabOrder", "startTab", "bottomBarLyrics", "safariTabBar", "verticalTabBar", "solidTabBar", "lyricBarAlignment",
        "tabBarShowsLabels", "librarySearchButton",
        "libraryOrder", "libraryShowsCreatedPlaylists", "libraryShowsCollectedPlaylists",
        "libraryShowsLiked", "libraryShowsLocalPlaylists", "libraryShowsDaily", "libraryShowsRecents", "libraryShowsRank",
        "libraryShowsCollections", "libraryShowsDownloads", "libraryShowsCloud",
        "collectionCoverStyle", "collectionCoverStyleLandscape",
        HomeFeed.hiddenSectionsKey,
    ]

    private func startObservingSectionDefaults() {
        guard sectionDefaultsObserver == nil else { return }
        sectionDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.persistActiveSectionSnapshot()
            }
        }
    }

    /// 每次用户在设置里改动任意板块配置（含 `@AppStorage("startTab")`）时，
    /// 实时同步回当前账号快照，避免不切账号直接杀 App 重启后被旧快照覆盖。
    func persistActiveSectionSnapshot() {
        guard !isApplyingSectionSnapshot, !activeSectionAccountKey.isEmpty else { return }
        let defaults = UserDefaults.standard
        var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] ?? [:]
        let snap = currentSectionSnapshot()
        if let existing = all[activeSectionAccountKey],
           NSDictionary(dictionary: existing).isEqual(to: snap) {
            return
        }
        isApplyingSectionSnapshot = true
        defer { isApplyingSectionSnapshot = false }
        all[activeSectionAccountKey] = snap
        defaults.set(all, forKey: Self.accountSectionsKey)
    }

    private func currentSectionSnapshot() -> [String: Any] {
        let defaults = UserDefaults.standard
        var snap: [String: Any] = [
            "showHome": showHome,
            "showExplore": showExplore,
            "showFM": showFM,
            "showSearch": showSearch,
            "showLibrary": showLibrary,
            "showLikedInCreated": showLikedInCreated,
            "audioQuality": audioQuality.rawValue,
            "audioQualityWifi": audioQualityWifi.rawValue,
            "audioQualityCellular": audioQualityCellular.rawValue,
            "downloadQuality": downloadQuality.rawValue,
            "appearance": appearance.rawValue,
            "openAlbumOnArtworkClick": openAlbumOnArtworkClick,
            "showLyricsTranslation": showLyricsTranslation,
            "lyricsAnnotation": lyricsAnnotation.rawValue,
            "verbatimLyrics": verbatimLyrics,
            "showMainWindowAmbientBackground": showMainWindowAmbientBackground,
            "mainWindowAmbientBackgroundIntensity": mainWindowAmbientBackgroundIntensity,
            "soundEffectPreset": soundEffectPreset.rawValue,
        ]
        for key in Self.sectionUserDefaultsKeys {
            if let value = defaults.object(forKey: key) {
                snap[key] = value
            }
        }
        return snap
    }

    private func applySectionSnapshot(_ snap: [String: Any]) {
        isApplyingSectionSnapshot = true
        defer { isApplyingSectionSnapshot = false }
        let defaults = UserDefaults.standard
        if let v = snap["showHome"] as? Bool { showHome = v }
        if let v = snap["showExplore"] as? Bool { showExplore = v }
        if let v = snap["showFM"] as? Bool { showFM = v }
        if let v = snap["showSearch"] as? Bool { showSearch = v }
        if let v = snap["showLibrary"] as? Bool { showLibrary = v }
        if let v = snap["showLikedInCreated"] as? Bool { showLikedInCreated = v }
        let fallbackQuality = (snap["audioQuality"] as? String).flatMap(AudioQuality.init(rawValue:))
        if let v = (snap["audioQualityWifi"] as? String).flatMap(AudioQuality.init(rawValue:)) ?? fallbackQuality {
            audioQualityWifi = v
        }
        if let v = (snap["audioQualityCellular"] as? String).flatMap(AudioQuality.init(rawValue:)) ?? fallbackQuality {
            audioQualityCellular = v
        }
        syncActiveAudioQuality()
        if let raw = snap["downloadQuality"] as? String, let v = AudioQuality(rawValue: raw) { downloadQuality = v }
        if let raw = snap["appearance"] as? String, let v = AppAppearance(rawValue: raw) { appearance = v }
        #if os(iOS)
        // 固定开启的三项不跟随快照（快照可能来自还带开关的旧版本）。
        openAlbumOnArtworkClick = true
        showLyricsTranslation = true
        lyricsSimplified = true
        #if os(iOS)
        musicHapticsEnabled = false
        musicHapticsMode = .full
        musicHapticsIntensity = .medium
        #endif
        #else
        if let v = snap["openAlbumOnArtworkClick"] as? Bool { openAlbumOnArtworkClick = v }
        if let v = snap["showLyricsTranslation"] as? Bool { showLyricsTranslation = v }
        #endif
        if let raw = snap["lyricsAnnotation"] as? String, let v = LyricsAnnotation(rawValue: raw) { lyricsAnnotation = v }
        #if os(iOS)
        verbatimLyrics = true
        #else
        if let v = snap["verbatimLyrics"] as? Bool { verbatimLyrics = v }
        #endif
        if let v = snap["showMainWindowAmbientBackground"] as? Bool { showMainWindowAmbientBackground = v }
        if let v = snap["mainWindowAmbientBackgroundIntensity"] as? Double { mainWindowAmbientBackgroundIntensity = v }
        if let raw = snap["soundEffectPreset"] as? String, let v = SoundEffectPreset(rawValue: raw) { soundEffectPreset = v }
        // Snapshots from before the vertical/solid dock must not inherit them from another account.
        if snap["verticalTabBar"] == nil { defaults.set(false, forKey: "verticalTabBar") }
        if snap["solidTabBar"] == nil { defaults.set(false, forKey: "solidTabBar") }
        for key in Self.sectionUserDefaultsKeys {
            if let value = snap[key] {
                defaults.set(value, forKey: key)
            }
        }
    }

    private func defaultSectionSnapshot() -> [String: Any] {
        var base: [String: Any] = [
            "showHome": true,
            "showExplore": true,
            "showFM": true,
            "showSearch": true,
            "showLibrary": true,
            "showLikedInCreated": false,
            "tabOrder": "home,explore,fm,search,library",
            "startTab": "library",
            "libraryOrder": "liked,localPlaylists,daily,recents,collections,downloads,cloud,rank",
            "libraryShowsCreatedPlaylists": true,
            "libraryShowsCollectedPlaylists": true,
            "libraryShowsLiked": true,
            "libraryShowsLocalPlaylists": true,
            "libraryShowsDaily": true,
            "libraryShowsRecents": true,
            "libraryShowsRank": true,
            "libraryShowsCollections": true,
            "libraryShowsDownloads": true,
            "libraryShowsCloud": true,
            HomeFeed.hiddenSectionsKey: "",
        ]
        if let imported = UserDefaults.standard.dictionary(forKey: Self.importedDefaultSectionsKey) {
            for (k, v) in imported { base[k] = v }
        }
        return base
    }

    /// 将当前已导入的配置保存为所有账号的默认配置，并重置旧账号快照，
    /// 后续切换到任意其他账号或新登录账号时都会以此为默认配置（不修改代码底层默认值）。
    func applyImportedDefaultSectionSnapshot() {
        let defaults = UserDefaults.standard
        let snap = currentSectionSnapshot()
        isApplyingSectionSnapshot = true
        defer { isApplyingSectionSnapshot = false }
        defaults.set(snap, forKey: Self.importedDefaultSectionsKey)
        let resetAll: [String: [String: Any]] = activeSectionAccountKey.isEmpty ? [:] : [activeSectionAccountKey: snap]
        defaults.set(resetAll, forKey: Self.accountSectionsKey)
    }

    func syncSectionSettings(forAccountKey nextKey: String?) {
        let target = nextKey ?? ""
        guard target != activeSectionAccountKey else { return }
        let defaults = UserDefaults.standard
        var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] ?? [:]
        let previous = activeSectionAccountKey
        let lastPersisted = defaults.string(forKey: Self.lastActiveSectionAccountKey) ?? ""
        if !previous.isEmpty {
            all[previous] = currentSectionSnapshot()
        }
        activeSectionAccountKey = target
        if !target.isEmpty {
            // 同一账号冷启动（或首次升级记录前）：当前 UserDefaults 本身就是该账号的最新设置，
            // 不能拿旧快照反向覆盖回去，而是把当前状态同步进快照。
            let isColdStartSameAccount = previous.isEmpty && (lastPersisted.isEmpty || lastPersisted == target)
            if isColdStartSameAccount {
                all[target] = currentSectionSnapshot()
            } else if let saved = all[target] {
                applySectionSnapshot(saved)
            } else {
                let crossPlatform = !previous.isEmpty && previous.prefix(3) != target.prefix(3)
                let initial = crossPlatform ? defaultSectionSnapshot() : currentSectionSnapshot()
                if crossPlatform { applySectionSnapshot(initial) }
                all[target] = initial
            }
        }
        isApplyingSectionSnapshot = true
        defer { isApplyingSectionSnapshot = false }
        defaults.set(all, forKey: Self.accountSectionsKey)
        if !target.isEmpty {
            defaults.set(target, forKey: Self.lastActiveSectionAccountKey)
        }
    }

    @Published var soundEffectPreset: SoundEffectPreset {
        didSet {
            UserDefaults.standard.set(soundEffectPreset.rawValue, forKey: Keys.soundEffectPreset)
            publishSoundEffectParameters()
        }
    }

    @Published private(set) var customEqualizerGains: [Float] {
        didSet {
            let normalized = EqualizerConfiguration(gains: customEqualizerGains).gains
            guard normalized == customEqualizerGains else {
                customEqualizerGains = normalized
                return
            }
            UserDefaults.standard.set(
                normalized.map(Double.init), forKey: Keys.customEqualizerGains)
            if soundEffectPreset == .custom { publishSoundEffectParameters() }
        }
    }

    var customEqualizerConfiguration: EqualizerConfiguration {
        EqualizerConfiguration(gains: customEqualizerGains)
    }

    var isCustomEqualizerEnabled: Bool {
        soundEffectPreset == .custom
    }

    func selectSoundEffect(_ preset: SoundEffectPreset) {
        soundEffectPreset = preset
    }

    func setCustomEqualizerEnabled(_ isEnabled: Bool) {
        if isEnabled {
            soundEffectPreset = .custom
        } else if soundEffectPreset == .custom {
            soundEffectPreset = .original
        }
    }

    func updateCustomEqualizerGain(at index: Int, to value: Float) {
        guard customEqualizerGains.indices.contains(index) else { return }
        var gains = customEqualizerGains
        gains[index] = min(
            max(value, EqualizerConfiguration.gainRange.lowerBound),
            EqualizerConfiguration.gainRange.upperBound)
        customEqualizerGains = gains
        if soundEffectPreset != .custom { soundEffectPreset = .custom }
    }

    func resetCustomEqualizer() {
        customEqualizerGains = EqualizerConfiguration.flat.gains
        if soundEffectPreset != .custom { soundEffectPreset = .custom }
    }

    /// 「我的方案」：用户保存的均衡器曲线，JSON 存在 UserDefaults。
    @Published private(set) var savedEqualizerPresets: [SavedEqualizerPreset] {
        didSet {
            SoundEffectPreferences.saveSavedPresets(
                savedEqualizerPresets, to: .standard, key: Keys.savedEqualizerPresets)
        }
    }

    /// 把当前自定义曲线存为方案；同名则覆盖，空名自动编号。
    func saveCurrentEqualizerPreset(named rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "我的方案 \(savedEqualizerPresets.count + 1)" : trimmed
        let preset = SavedEqualizerPreset(name: name, gains: customEqualizerGains)
        if let index = savedEqualizerPresets.firstIndex(where: { $0.name == name }) {
            savedEqualizerPresets[index] = preset
        } else {
            savedEqualizerPresets.append(preset)
        }
    }

    func applySavedEqualizerPreset(_ preset: SavedEqualizerPreset) {
        customEqualizerGains = preset.configuration.gains
        if soundEffectPreset != .custom { soundEffectPreset = .custom }
    }

    func deleteSavedEqualizerPresets(at offsets: IndexSet) {
        savedEqualizerPresets.remove(atOffsets: offsets)
    }

    func applyCustomEqualizerGains(_ gains: [Float]) {
        customEqualizerGains = EqualizerConfiguration(gains: gains).gains
    }

    private func publishSoundEffectParameters() {
        SoundEffectParameterStore.publish(SoundEffectParameters(
            preset: soundEffectPreset,
            custom: customEqualizerConfiguration))
    }
    #endif

    private init() {
        let defaults = UserDefaults.standard
        // 音质可选（七档）；旧键里存的 higher 归到极高；Wi-Fi / 移动数据默认承接原音质。
        let legacyQuality = AudioQuality(rawValue: defaults.string(forKey: Keys.quality) ?? "") ?? .exhigh
        let initialWifiQuality = AudioQuality(rawValue: defaults.string(forKey: Keys.qualityWifi) ?? "") ?? legacyQuality
        let initialCellularQuality = AudioQuality(rawValue: defaults.string(forKey: Keys.qualityCellular) ?? "") ?? legacyQuality
        audioQualityWifi = initialWifiQuality
        audioQualityCellular = initialCellularQuality
        audioQuality = initialWifiQuality
        appLanguage = AppLanguage(rawValue: defaults.string(forKey: Keys.appLanguage) ?? "") ?? .system
        downloadQuality = AudioQuality(rawValue: defaults.string(forKey: Keys.downloadQuality) ?? "") ?? .exhigh
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        // 先读到局部变量再赋值：`init` 里所有存储属性初始化完成之前不能读 self。
        let vHome = defaults.object(forKey: Keys.showHome) as? Bool ?? true
        let vFM = defaults.object(forKey: Keys.showFM) as? Bool ?? true
        let vLibrary = defaults.object(forKey: Keys.showLibrary) as? Bool ?? true
        let vExplore = defaults.object(forKey: Keys.showExplore) as? Bool ?? true
        showHome = vHome
        showFM = vFM
        showLibrary = vLibrary
        showExplore = vExplore
        // 2026-12-29 用户指令：五个板块（含「搜索」）改为默认全开。
        // 一次性迁移键 `settings.searchOnMigratedV1` 将历史默认关闭的旧安装及分账号快照切回开启；
        // 之后用户手动关闭搜索不再覆盖。如需回滚，删除该迁移键或改回默认 false。
        if defaults.object(forKey: Keys.searchOnMigrated) == nil {
            defaults.set(true, forKey: Keys.showSearch)
            if var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] {
                for key in all.keys {
                    all[key]?["showSearch"] = true
                }
                defaults.set(all, forKey: Self.accountSectionsKey)
            }
            defaults.set(true, forKey: Keys.searchOnMigrated)
        }
        let vSearch = defaults.object(forKey: Keys.showSearch) as? Bool ?? true
        showSearch = vSearch
        searchAutoKeyboard = defaults.object(forKey: Keys.searchAutoKeyboard) as? Bool ?? false
        keepPlayerScreenOn = defaults.bool(forKey: Keys.keepPlayerScreenOn)
        landscapeAutoNowPlaying = defaults.bool(forKey: Keys.landscapeAutoNowPlaying)
        preferLocal = defaults.bool(forKey: Keys.preferLocal)
        // 上报改为主动开启。仅迁移从未手动设置的安装，回滚时只撤销未手选的默认值。
        let reportMigration = "settings.durationReportOptInV1"
        if !defaults.bool(forKey: reportMigration) {
            if defaults.object(forKey: Keys.durationReportEnabled) == nil {
                defaults.set(false, forKey: Keys.durationReportEnabled)
            }
            defaults.set(true, forKey: reportMigration)
        }
        durationReportEnabled = defaults.bool(forKey: Keys.durationReportEnabled)
        durationReportNetease = defaults.object(forKey: Keys.durationReportNetease) as? Bool ?? true
        durationReportQQ = defaults.object(forKey: Keys.durationReportQQ) as? Bool ?? true
        durationReportQishui = defaults.object(forKey: Keys.durationReportQishui) as? Bool ?? true
        durationReportKugou = defaults.object(forKey: Keys.durationReportKugou) as? Bool ?? true
        let savedPreloadCount = defaults.object(forKey: Keys.preloadCount) as? Int ?? 1
        preloadCount = min(max(savedPreloadCount, Self.preloadCountRange.lowerBound), Self.preloadCountRange.upperBound)
        preloadWifiOnly = defaults.object(forKey: Keys.preloadWifiOnly) as? Bool ?? true
        #if os(iOS)
        let savedForce120Hz = defaults.object(forKey: Keys.force120Hz) as? Bool ?? false
        force120Hz = savedForce120Hz
        Task { @MainActor in
            HighRefreshRateController.shared.apply(enabled: savedForce120Hz)
        }
        #endif
        // 新默认：竖屏「渐变封面柔和」、横屏「Cover Flow」。
        // 老安装这两个键已有值（多为 classic），只改默认值不会生效，这里一次性摆正；
        // 各账号的板块快照里也存着这两项，一并改写，否则切账号会被旧快照覆盖回去。
        // 回滚：删掉 settings.coverStyleGradientMigrated 再在设置里手动选回经典封面。
        if defaults.object(forKey: Keys.coverStyleGradientMigrated) == nil {
            defaults.set("gradient", forKey: "collectionCoverStyle")
            defaults.set("coverFlow", forKey: "collectionCoverStyleLandscape")
            #if os(iOS)
            if var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] {
                var changed = false
                for (key, var snap) in all {
                    if snap["collectionCoverStyle"] != nil || snap["collectionCoverStyleLandscape"] != nil {
                        snap["collectionCoverStyle"] = "gradient"
                        snap["collectionCoverStyleLandscape"] = "coverFlow"
                        all[key] = snap
                        changed = true
                    }
                }
                if changed { defaults.set(all, forKey: Self.accountSectionsKey) }
            }
            #endif
            defaults.set(true, forKey: Keys.coverStyleGradientMigrated)
        }
        // 横屏默认改成 Cover Flow。只把仍是上一次强制的 "gradientFlow" 的安装搬过来，
        // 手动选过流光的保持不动。回滚：删掉 settings.coverStyleCoverFlowMigrated，
        // 再到设置里手动选回「渐变封面」。
        if defaults.object(forKey: Keys.coverStyleCoverFlowMigrated) == nil {
            if (defaults.string(forKey: "collectionCoverStyleLandscape") ?? "") == "gradientFlow" {
                defaults.set("coverFlow", forKey: "collectionCoverStyleLandscape")
            }
            #if os(iOS)
            if var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] {
                var changed = false
                for (key, var snap) in all {
                    if (snap["collectionCoverStyleLandscape"] as? String) == "gradientFlow" {
                        snap["collectionCoverStyleLandscape"] = "coverFlow"
                        all[key] = snap
                        changed = true
                    }
                }
                if changed { defaults.set(all, forKey: Self.accountSectionsKey) }
            }
            #endif
            defaults.set(true, forKey: Keys.coverStyleCoverFlowMigrated)
        }
        // 新默认排布：推荐 · 精选 · 漫游 · 搜索 · 我的。老安装的键已经写过，
        // 只改默认值不会生效，所以这里一次性把顺序和「精选」摆正。
        if defaults.object(forKey: Keys.sectionLayoutMigrated) == nil {
            defaults.set("home,explore,fm,search,library", forKey: "tabOrder")
            defaults.set(true, forKey: Keys.showExplore)
            showExplore = true
            defaults.set(true, forKey: Keys.sectionLayoutMigrated)
        }
        // 一次性迁移默认板块顺序（仅替换未改动的旧默认值，不动用户自定义排序；
        // 回滚只需删除 sectionOrderV2Migrated 或在设置中手动调整）。
        if defaults.object(forKey: Keys.sectionOrderV2Migrated) == nil {
            let newTabOrder = "home,explore,fm,search,library"
            let oldTabOrder = "home,explore,library,search"
            let newLibraryOrder = "liked,localPlaylists,daily,recents,collections,downloads,cloud,rank"
            let oldLibraryOrder = "liked,daily,recents,rank,collections,downloads,cloud"
            if let curTab = defaults.string(forKey: "tabOrder"), curTab == oldTabOrder {
                defaults.set(newTabOrder, forKey: "tabOrder")
            } else if defaults.object(forKey: "tabOrder") == nil {
                defaults.set(newTabOrder, forKey: "tabOrder")
            }
            if let curLib = defaults.string(forKey: "libraryOrder"), curLib == oldLibraryOrder {
                defaults.set(newLibraryOrder, forKey: "libraryOrder")
            } else if defaults.object(forKey: "libraryOrder") == nil {
                defaults.set(newLibraryOrder, forKey: "libraryOrder")
            }
            #if os(iOS)
            if var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] {
                var changed = false
                for (k, var snap) in all {
                    if (snap["tabOrder"] as? String) == oldTabOrder {
                        snap["tabOrder"] = newTabOrder
                        changed = true
                    }
                    if (snap["libraryOrder"] as? String) == oldLibraryOrder {
                        snap["libraryOrder"] = newLibraryOrder
                        changed = true
                    }
                    all[k] = snap
                }
                if changed { defaults.set(all, forKey: Self.accountSectionsKey) }
            }
            #endif
            defaults.set(true, forKey: Keys.sectionOrderV2Migrated)
        }
        if defaults.object(forKey: Keys.localPlaylistsInLibraryMigrated) == nil {
            func insertingLocalPlaylists(in raw: String) -> String {
                var keys = raw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard !keys.contains("localPlaylists") else { return raw }
                if let idx = keys.firstIndex(of: "liked") {
                    keys.insert("localPlaylists", at: idx + 1)
                } else {
                    keys.insert("localPlaylists", at: 0)
                }
                return keys.joined(separator: ",")
            }
            if let curLib = defaults.string(forKey: "libraryOrder"), !curLib.isEmpty {
                defaults.set(insertingLocalPlaylists(in: curLib), forKey: "libraryOrder")
            } else {
                defaults.set("liked,localPlaylists,daily,recents,collections,downloads,cloud,rank", forKey: "libraryOrder")
            }
            if defaults.object(forKey: "libraryShowsLocalPlaylists") == nil {
                defaults.set(true, forKey: "libraryShowsLocalPlaylists")
            }
            #if os(iOS)
            if var all = defaults.dictionary(forKey: Self.accountSectionsKey) as? [String: [String: Any]] {
                var changed = false
                for (k, var snap) in all {
                    if let lib = snap["libraryOrder"] as? String, !lib.isEmpty {
                        let next = insertingLocalPlaylists(in: lib)
                        if next != lib {
                            snap["libraryOrder"] = next
                            all[k] = snap
                            changed = true
                        }
                    }
                }
                if changed { defaults.set(all, forKey: Self.accountSectionsKey) }
            }
            #endif
            defaults.set(true, forKey: Keys.localPlaylistsInLibraryMigrated)
        }
        // 「我的」是兜底板块：只要还有别的板块开着，它就必须是开的（老数据里可能存成非法组合）。
        if !vLibrary && (vHome || vExplore || vFM || vSearch) { showLibrary = true }
        if defaults.object(forKey: Keys.showLikedInCreatedMigrated) == nil {
            defaults.set(false, forKey: Keys.showLikedInCreated)
            defaults.set(true, forKey: Keys.showLikedInCreatedMigrated)
        }
        showLikedInCreated = defaults.object(forKey: Keys.showLikedInCreated) as? Bool ?? false
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        #if os(macOS)
        // 与 iOS 一样固定沉浸模式；保留旧偏好，回滚时可恢复。
        nowPlayingMode = .immersive
        landscapeNowPlayingStyle = .immersive
        #else
        // 删除旧键本身就是一次性迁移：不存在时不写入。
        for key in [Keys.nowPlayingMode, Keys.landscapeNowPlayingStyle] where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
        #endif
        #if os(iOS)
        // iOS 端这三项已从设置里移除，行为固定开启；旧版本存过的 false 一并纠正成 true。
        // 键名保留，旧快照/同步数据仍能读写，不影响回滚。
        openAlbumOnArtworkClick = true
        defaults.set(true, forKey: Keys.openAlbumOnArtworkClick)
        showLyricsTranslation = true
        lyricsSimplified = true
        #if os(iOS)
        musicHapticsEnabled = false
        musicHapticsMode = .full
        musicHapticsIntensity = .medium
        #endif
        defaults.set(true, forKey: Keys.showTranslation)
        #else
        openAlbumOnArtworkClick = defaults.object(forKey: Keys.openAlbumOnArtworkClick) as? Bool ?? true
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        lyricsSimplified = defaults.object(forKey: Keys.lyricsSimplified) as? Bool ?? true
        #if os(iOS)
        musicHapticsEnabled = defaults.bool(forKey: Keys.musicHapticsEnabled)
        musicHapticsMode = MusicHapticsMode(rawValue: defaults.string(forKey: Keys.musicHapticsMode) ?? "") ?? .full
        musicHapticsIntensity = MusicHapticsIntensity(rawValue: defaults.string(forKey: Keys.musicHapticsIntensity) ?? "") ?? .medium
        #endif
        #endif
        // Carry over the old on/off romaji toggle for anyone who had it on.
        lyricsAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        #if os(iOS)
        verbatimLyrics = true
        defaults.set(true, forKey: Keys.verbatimLyrics)
        #else
        verbatimLyrics = defaults.object(forKey: Keys.verbatimLyrics) as? Bool ?? true
        #endif
        uiFontScale = min(
            max(defaults.object(forKey: Keys.uiFontScale) as? Double ?? 1, Self.uiFontScaleRange.lowerBound),
            Self.uiFontScaleRange.upperBound
        )
        // 用户要求「动态封面」与「系统播放器歌词」默认开启；老安装一次性迁移为开启，用户后续仍可在设置里手动关闭。
        // 回滚：移除 Keys.motionCoverAndSystemLyricsDefaultOnMigrated 并将 motionCoverEnabled 默认值恢复为 false。
        if defaults.object(forKey: Keys.motionCoverAndSystemLyricsDefaultOnMigrated) == nil {
            defaults.set(true, forKey: Keys.motionCoverEnabled)
            #if os(iOS)
            defaults.set(true, forKey: Keys.systemPlayerLyricsEnabled)
            #endif
            defaults.set(true, forKey: Keys.motionCoverAndSystemLyricsDefaultOnMigrated)
        }
        // 用户要求：副歌定位默认开启「区域」，播放控制条进度条美化默认关闭、切歌按钮默认开启；老安装一次性迁移，用户后续仍可在设置中修改。
        // 回滚：移除 Keys.chorusRegionAndControlBarDefaultsMigrated 并将 chorusDisplayMode 默认值恢复为 .marker。
        if defaults.object(forKey: Keys.chorusRegionAndControlBarDefaultsMigrated) == nil {
            defaults.set(ChorusDisplayMode.region.rawValue, forKey: Keys.chorusDisplayMode)
            defaults.set(false, forKey: Keys.miniPlayerProgressEnabled)
            defaults.set(true, forKey: Keys.miniPlayerTrackButtonsEnabled)
            defaults.set(true, forKey: Keys.chorusRegionAndControlBarDefaultsMigrated)
        }
        motionCoverEnabled = defaults.object(forKey: Keys.motionCoverEnabled) as? Bool ?? true
        miniPlayerProgressEnabled = defaults.object(forKey: Keys.miniPlayerProgressEnabled) as? Bool ?? false
        miniPlayerTrackButtonsEnabled = defaults.object(forKey: Keys.miniPlayerTrackButtonsEnabled) as? Bool ?? true
        miniPlayerLyricsEnabled = defaults.object(forKey: Keys.miniPlayerLyricsEnabled) as? Bool ?? false
        lockScreenArtworkEnabled = defaults.object(forKey: Keys.lockScreenArtworkEnabled) as? Bool ?? false
        #if os(iOS)
        systemPlayerLyricsEnabled = defaults.object(forKey: Keys.systemPlayerLyricsEnabled) as? Bool ?? true
        #endif
        appleMusicPlayerEnabled = defaults.object(forKey: Keys.appleMusicPlayerEnabled) as? Bool ?? false
        chorusDisplayMode = defaults.string(forKey: Keys.chorusDisplayMode)
            .flatMap(ChorusDisplayMode.init(rawValue:)) ?? .region
        playerBottomActions = PlayerBottomAction.normalize(defaults.stringArray(forKey: Keys.playerBottomActions) ?? [])
        playerBottomLiquidButtons = defaults.object(forKey: Keys.playerBottomLiquidButtons) as? Bool ?? true
        lyricsScale = min(
            max(defaults.object(forKey: Keys.lyricsScale) as? Double ?? 1, Self.lyricsScaleRange.lowerBound),
            Self.lyricsScaleRange.upperBound
        )
        lyricsAlignment = defaults.string(forKey: Keys.lyricsAlignment)
            .flatMap(LyricsAlignment.init(rawValue:)) ?? .left
        hideTransportWhilePlaying = defaults.object(forKey: Keys.hideTransportWhilePlaying) as? Bool ?? false
        lyricProgressFillEnabled = defaults.object(forKey: Keys.lyricProgressFillEnabled) as? Bool ?? true
        lyricProgressFillOpacity = min(
            max(defaults.object(forKey: Keys.lyricProgressFillOpacity) as? Double ?? 0.16,
                Self.lyricProgressFillOpacityRange.lowerBound),
            Self.lyricProgressFillOpacityRange.upperBound
        )
        resolveWatchdogSeconds = min(
            max(defaults.object(forKey: Keys.resolveWatchdogSeconds) as? Double ?? 10,
                Self.resolveWatchdogSecondsRange.lowerBound),
            Self.resolveWatchdogSecondsRange.upperBound
        )
        lyricsFontName = defaults.string(forKey: Keys.lyricsFontName) ?? ""
        // 单一颜色；旧版本按外观存了两份，启动时把任意一份非空的迁过来。
        var storedColor = defaults.string(forKey: Keys.lyricsColor) ?? ""
        if storedColor.isEmpty {
            let legacyLight = defaults.string(forKey: Keys.lyricsColorLight) ?? ""
            let legacyDark = defaults.string(forKey: Keys.lyricsColorDark) ?? ""
            storedColor = legacyLight.isEmpty ? legacyDark : legacyLight
            if !storedColor.isEmpty { defaults.set(storedColor, forKey: Keys.lyricsColor) }
        }
        // One-time player-only switch to white for artwork backgrounds. Re-enable
        // custom ink to restore the old palette; never overwrite its colors or flow.
        #if os(iOS)
        if defaults.object(forKey: Keys.playerCustomInk) == nil {
            defaults.set(false, forKey: Keys.playerCustomInk)
        }
        #endif
        playerCustomInk = defaults.bool(forKey: Keys.playerCustomInk)
        lyricsColor = storedColor
        lyricsFlowEnabled = defaults.bool(forKey: Keys.lyricsFlow)
        lyricsFlowFrom = defaults.string(forKey: Keys.lyricsFlowFrom) ?? Self.defaultFlowFrom
        lyricsFlowTo = defaults.string(forKey: Keys.lyricsFlowTo) ?? Self.defaultFlowTo
        showLyricsTimeLine = defaults.object(forKey: Keys.showLyricsTimeLine) as? Bool ?? false
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        // 自动续播默认关；「主动暂停就不续」默认开——这条是新功能的默认语义，
        // 用户打开自动续播时不必再想一遍「我上次是暂停还是被杀掉」。
        #if os(iOS)
        allowConcurrentPlayback = defaults.bool(forKey: Keys.allowConcurrentPlayback)
        #endif
        autoResumeOnLaunch = defaults.object(forKey: Keys.autoResumeOnLaunch) as? Bool ?? false
        autoResumeSkipsUserPause =
            defaults.object(forKey: Keys.autoResumeSkipsUserPause) as? Bool ?? true
        lastSessionWasPlaying =
            defaults.object(forKey: Keys.lastSessionWasPlaying) as? Bool ?? false
        #if os(macOS)
        automixEnabled = defaults.object(forKey: Keys.automix) as? Bool ?? false
        automixTransitionsEnabled =
            defaults.object(forKey: Keys.automixTransitions) as? Bool ?? true
        automixOrderEnabled = defaults.object(forKey: Keys.automixOrder) as? Bool ?? false
        automixStemsEnabled = defaults.object(forKey: Keys.automixStems) as? Bool ?? false
        loudnessCompensationEnabled =
            defaults.object(forKey: Keys.loudnessCompensation) as? Bool ?? true
        audioCacheLimit = (defaults.object(forKey: Keys.audioCacheLimit) as? Int64)
            ?? Self.defaultAudioCacheLimit
        outputDeviceUID = defaults.string(forKey: Keys.outputDevice) ?? ""
        #endif
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        // 主界面环境色默认关闭；老版本默认开启，这里做一次迁移把它关掉。
        if defaults.object(forKey: Keys.mainWindowAmbientBackgroundOffMigrated) == nil {
            defaults.set(false, forKey: Keys.mainWindowAmbientBackground)
            defaults.set(true, forKey: Keys.mainWindowAmbientBackgroundOffMigrated)
        }
        showMainWindowAmbientBackground = defaults.object(
            forKey: Keys.mainWindowAmbientBackground
        ) as? Bool ?? false
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
        #if os(iOS)
        customProfileBios = defaults.dictionary(forKey: Keys.customProfileBios) as? [String: String] ?? [:]
        soundEffectPreset = SoundEffectPreferences.preset(
            from: defaults, key: Keys.soundEffectPreset)
        customEqualizerGains = SoundEffectPreferences.customConfiguration(
            from: defaults, key: Keys.customEqualizerGains).gains
        if let saved = SoundEffectPreferences.savedPresets(
            from: defaults, key: Keys.savedEqualizerPresets) {
            savedEqualizerPresets = saved
        } else {
            // 首次使用：种一条按 AirPods Pro 轰头 + 人声饱满调的方案，
            // 免得十个频段逐个拖。删掉后键已存在，不会再种回来。
            savedEqualizerPresets = [SavedEqualizerPreset(
                name: "轰头·人声饱满",
                gains: EqualizerConfiguration.headThumpingVocal.gains)]
            SoundEffectPreferences.saveSavedPresets(
                savedEqualizerPresets, to: defaults, key: Keys.savedEqualizerPresets)
        }
        publishSoundEffectParameters()
        startObservingSectionDefaults()
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isCellularNetwork = DownloadManager.shared.network.cellular
            self.syncActiveAudioQuality()
            self.networkQualityCancellable = DownloadManager.shared.$network
                .map(\.cellular)
                .removeDuplicates()
                .sink { [weak self] cellular in
                    guard let self else { return }
                    self.isCellularNetwork = cellular
                    self.syncActiveAudioQuality()
                }
        }
    }
}


struct SavedPlaybackAccount {
    let platform: ProviderSongSource
    let id: String
    var isMember: Bool?
    let credentials: [String: String]
    var key: String { platform.rawValue + ":" + id }

    static func memberBadge(_ value: String) -> Bool {
        let badge = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !badge.isEmpty && !["非会员", "普通会员", "会员状态未知"].contains(badge)
    }
}

@MainActor
final class PlaybackSources: ObservableObject {
    enum Mode: String, CaseIterable {
        /// 路径优先：官方（含跨官方匹配）→ 其他已登录平台 → 自定义音源，每层各自从高到低取档。
        case pathPriority = "path"
        /// 音质优先：外层按档位从高到低，每档依次 官方 → 其他已登录平台 → 自定义音源。
        case qualityPriority = "quality"
        case official, accounts, custom

        static var allCases: [Mode] {
            [.pathPriority, .qualityPriority, .official, .accounts, .custom]
        }

        /// 旧版本存的是 "automatic"/"auto"/空串：统一迁移到路径优先。
        init(stored value: String?) {
            let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch raw {
            case "", "automatic", "auto": self = .pathPriority
            default: self = Mode(rawValue: raw) ?? .pathPriority
            }
        }

        /// 弹窗中展示的来源说明（不含适用人群）。
        var summary: String {
            switch self {
            case .pathPriority: String(localized: "路径优先 · 先在当前平台从目标音质逐档降低。全部不可用时，再依次尝试其他已登录平台、自定义音源，每条路径都从目标音质开始。", bundle: AppLanguage.bundle)
            case .qualityPriority: String(localized: "音质优先 · 先在所有可用来源查找目标音质，命中即播放。都不可用时再降低一档。", bundle: AppLanguage.bundle)
            case .official: String(localized: "官方 · 仅使用当前平台的官方音源，目标音质不可用时逐档降低。", bundle: AppLanguage.bundle)
            case .accounts: String(localized: "其他已登录平台 · 只使用其他已登录平台的音源。", bundle: AppLanguage.bundle)
            case .custom: String(localized: "自定义音源 · 仅使用已启用的第三方音源，跳过官方和其他平台的查找，通常比路径优先更快。", bundle: AppLanguage.bundle)
            }
        }

        /// 适用人群文案；在来源说明弹窗内高亮展示。
        var audienceHint: String {
            switch self {
            case .pathPriority: String(localized: "适合当前平台会员，其他来源可补充缺少版权的歌曲。", bundle: AppLanguage.bundle)
            case .qualityPriority: String(localized: "适合同时有会员和自定义音源的用户。", bundle: AppLanguage.bundle)
            case .official: String(localized: "适合以当前平台官方音源为主、希望稳定获得官方音质的用户。", bundle: AppLanguage.bundle)
            case .accounts: String(localized: "适合在其他平台有会员、希望保留当前歌单的用户。", bundle: AppLanguage.bundle)
            case .custom: String(localized: "适合只使用第三方音源的用户。", bundle: AppLanguage.bundle)
            }
        }


        var title: String {
            switch self {
            case .pathPriority: String(localized: "自动（路径优先）", bundle: AppLanguage.bundle)
            case .qualityPriority: String(localized: "自动（音质优先）", bundle: AppLanguage.bundle)
            case .official: String(localized: "官方", bundle: AppLanguage.bundle)
            case .accounts: String(localized: "其他已登录平台", bundle: AppLanguage.bundle)
            case .custom: String(localized: "自定义音源", bundle: AppLanguage.bundle)
            }
        }

        /// 两个自动模式各层全试。
        var isAutomatic: Bool { self == .pathPriority || self == .qualityPriority }
        var allowsOfficial: Bool { isAutomatic || self == .official }
        var allowsAccounts: Bool { isAutomatic || self == .accounts }
        var allowsCustom: Bool { isAutomatic || self == .custom }
    }
    static let shared = PlaybackSources()
    static let modeKey = "playbackSourceSelection.v3"
    static let importedDefaultModeKey = "playbackSourceDefault.v1"

    /// 播放来源跟着账号走：每个账号各记一份选择。
    private var scopeKey: String {
        if let platform = ExtraPlatformAuthStore.shared.activePlatform, !ExtraPlatformAuthStore.shared.activeAccountID.isEmpty {
            return "\(platform.rawValue):\(ExtraPlatformAuthStore.shared.activeAccountID)"
        }
        return "netease:\(AccountStore.shared.authenticatedAccountID ?? 0)"
    }

    private var selection: [String: String] {
        (UserDefaults.standard.dictionary(forKey: Self.modeKey) as? [String: String]) ?? [:]
    }

    var mode: Mode {
        Mode(stored: selection[scopeKey] ?? UserDefaults.standard.string(forKey: Self.importedDefaultModeKey))
    }

    func setMode(_ value: Mode) {
        objectWillChange.send()
        var map = selection
        map[scopeKey] = value.rawValue
        UserDefaults.standard.set(map, forKey: Self.modeKey)
    }

    func setImportedDefaultMode(_ value: Mode) {
        objectWillChange.send()
        UserDefaults.standard.set(value.rawValue, forKey: Self.importedDefaultModeKey)
        UserDefaults.standard.set([scopeKey: value.rawValue], forKey: Self.modeKey)
    }

    /// 全部已保存账号（不按平台过滤，调用方自己按账号排除）。
    func savedAccounts() -> [SavedPlaybackAccount] {
        AccountStore.shared.savedPlaybackAccounts() + QQMusicAuth.shared.savedPlaybackAccounts() +
            ExtraPlatformAuthStore.shared.savedPlaybackAccounts()
    }

    func savedAccounts(excluding platform: ProviderSongSource) -> [SavedPlaybackAccount] {
        savedAccounts().filter { $0.platform != platform }
    }

    func rankedAccounts(excluding platform: ProviderSongSource) async -> [SavedPlaybackAccount] {
        var accounts = savedAccounts(excluding: platform)
        for index in accounts.indices where accounts[index].platform == .netease && accounts[index].isMember == nil {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 6
            let client = MusicClient(configuration: configuration, persistsCookies: false)
            client.setCookies(accounts[index].credentials)
            if let fresh = try? await MusicAPI.userAccount(using: client), String(fresh.userId) == accounts[index].id {
                accounts[index].isMember = fresh.vipType > 0
            }
        }
        // 会员优先：已知 VIP 最前，未刷新（nil）居中，明确非会员最后。
        func rank(_ account: SavedPlaybackAccount) -> Int {
            guard let member = account.isMember else { return 1 }
            return member ? 2 : 0
        }
        return accounts.sorted { rank($0) > rank($1) }
    }

    private init() {
        #if os(iOS)
        // 自定义音源已移除：清掉旧版本保存的音源清单与全局选择。
        UserDefaults.standard.removeObject(forKey: "playbackSourceManifests")
        UserDefaults.standard.removeObject(forKey: "playbackSourceSelection.v2")
        // Apple Music 试听已移除：清掉旧版本登记的试听直链注册表。
        UserDefaults.standard.removeObject(forKey: "applePreviewRegistry.v1")
        #endif
    }

    /// 只接受 https 直链。
    nonisolated static func mediaURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }
}

enum PlaybackTrackMatch {
    nonisolated static func matches(_ original: Track, _ candidate: Track, allowCrossScriptArtist: Bool = false) -> Bool {
        !candidate.noCopyright && matches(original, title: candidate.name, artist: candidate.artistNames,
                                          album: candidate.album.name,
                                          durationMS: Double(candidate.durationMS),
                                          allowCrossScriptArtist: allowCrossScriptArtist)
    }

    /// 文本归一：繁转简、去空白、小写（跨平台比对歌名/歌手用，兼容港区/台区 Spotify 繁体元数据）。
    nonisolated static func key(_ value: String) -> String {
        toSimplified(value).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    nonisolated static func toSimplified(_ value: String) -> String {
        value.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? value
    }

    /// 构造跨平台借源搜索关键词列表（去版本后缀、取主歌手、附带繁转简与常见英文→中文歌手别名），
    /// 避免 `A / B`、`- Remaster` 或 `Jay Chou` 拖垮国内搜索命中率；始终携带歌手名以防搜到翻唱。
    nonisolated static func searchQueries(for track: Track) -> [String] {
        let primaryArtist = track.artists.first?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artistHint = primaryArtist.isEmpty ? track.artistNames : primaryArtist
        let stripped = strippedTitle(track.name)
        let cleanTitle = toSimplified(stripped.isEmpty ? track.name : stripped)
        var candidates: [String] = []
        if let cnAlias = preferredChineseAlias(for: artistHint) {
            candidates.append(cleanTitle + " " + cnAlias)
        }
        candidates.append(cleanTitle + " " + toSimplified(artistHint))
        candidates.append(track.name + " " + artistHint)
        candidates.append(toSimplified(track.name + " " + track.artistNames))
        var seen = Set<String>()
        var out: [String] = []
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    /// 跨平台常见中英文/艺名等价组（双向匹配，严格限定同一位歌手，绝不把翻唱歌手误判成原唱）。
    nonisolated private static let artistAliasGroups: [[String]] = [
        ["jaychou", "周杰伦"],
        ["easonchan", "陈奕迅"],
        ["jjlin", "林俊杰"],
        ["g.e.m.", "gem", "gemtang", "邓紫棋", "g.e.m.邓紫棋"],
        ["mayday", "五月天"],
        ["fayewong", "王菲"],
        ["stefaniesun", "孙燕姿"],
        ["khalilfong", "方大同"],
        ["davidtao", "陶喆"],
        ["leehomwang", "王力宏"],
        ["jolintsai", "蔡依林"],
        ["amei", "a-mei", "changhuimei", "张惠妹"],
        ["jokerxue", "薛之谦"],
        ["lironghao", "李荣浩"],
        ["ericchou", "周兴哲"],
        ["silencewang", "汪苏泷"],
        ["tanyachua", "蔡健雅"],
        ["fishleong", "梁静茹"],
        ["hebetien", "田馥甄"],
        ["yogalin", "林宥嘉"],
        ["sodagreen", "苏打绿", "鱼丁糸"],
        ["lalahsu", "徐佳莹"],
        ["hinscheung", "张敬轩"],
        ["terencelam", "林家谦"],
        ["gareth.t", "garetht", "汤令山"],
        ["mccheung", "张天赋", "mc张天赋"],
        ["alantam", "谭咏麟"],
        ["ekincheng", "郑伊健"],
        ["lesliecheung", "张国荣"],
        ["jackycheung", "张学友"],
        ["andylau", "刘德华"],
        ["aaronkwok", "郭富城"],
        ["leonlai", "黎明"],
        ["sammicheng", "郑秀文"],
        ["miriamyeung", "杨千嬅"],
        ["joeyyung", "容祖儿"],
        ["kellychen", "陈慧琳"],
        ["karenmok", "莫文蔚"],
        ["reneliu", "reneeliu", "刘若英"],
        ["cyndiwang", "王心凌"],
        ["rainieyang", "杨丞琳"],
        ["angelachang", "张韶涵"],
        ["janezhang", "张靓颖"],
        ["zhoushen", "charliezhou", "周深"],
        ["maobuyi", "毛不易"],
        ["xusong", "vae", "许嵩"],
        ["huachenyu", "华晨宇"],
        ["taylorswift", "泰勒斯威夫特", "泰勒·斯威夫特"],
        ["edsheeran", "艾德希兰"],
        ["justinbieber", "贾斯汀比伯"],
        ["adele", "阿黛尔"],
        ["coldplay", "酷玩乐队"],
        ["maroon5", "魔力红"],
        ["brunomars", "火星哥"],
        ["billieeilish", "碧梨"],
        ["kenshiyonezu", "米津玄师"],
        ["hikaruutada", "utadahikaru", "宇多田光"],
        ["iu", "李知恩"],
        ["g-dragon", "gdragon", "权志龙"],
    ]

    nonisolated private static let artistAliasMap: [String: Set<String>] = {
        var map: [String: Set<String>] = [:]
        for group in artistAliasGroups {
            let set = Set(group)
            for name in group { map[name, default: []].formUnion(set) }
        }
        return map
    }()

    nonisolated private static func preferredChineseAlias(for artist: String) -> String? {
        let k = key(artist)
        guard !hasCJK(k), let group = artistAliasMap[k] else { return nil }
        return group.first { hasCJK($0) }
    }

    nonisolated private static func expandedArtistSet(_ names: Set<String>) -> Set<String> {
        var out = names
        for name in names {
            if let aliases = artistAliasMap[name] { out.formUnion(aliases) }
        }
        return out
    }

    /// 第二轮兜底搜索词（仅第一轮所有平台严格匹配都未命中，且来源为 Spotify 跨语种歌手时使用）：
    /// 优先「歌名 + 专辑名」，其次「纯歌名」，再由专辑/精确时长过滤原唱。
    nonisolated static func crossScriptFallbackQueries(for track: Track) -> [String] {
        let stripped = strippedTitle(track.name)
        let cleanTitle = toSimplified(stripped.isEmpty ? track.name : stripped).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return [] }
        let cleanAlbum = toSimplified(strippedTitle(track.album.name)).trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String] = []
        if !cleanAlbum.isEmpty, key(cleanAlbum) != key(cleanTitle) {
            out.append(cleanTitle + " " + cleanAlbum)
        }
        out.append(cleanTitle)
        return out
    }

    nonisolated static func matches(_ original: Track, title: String, artist: String, album: String = "",
                                    durationMS: Double, allowCrossScriptArtist: Bool = false) -> Bool {
        guard !original.isCloud, !key(original.name).isEmpty else { return false }
        guard sameTitle(original.name, title) else { return false }
        // 严格核对歌手身份：完全相同、中英文等价别名命中、或互相包含（如 G.E.M. vs G.E.M.邓紫棋）才算同一位歌手；
        // 绝不把无版权平台上的其他翻唱歌手误判成原唱，确保继续向后续有版权的平台借源。
        let wanted = expandedArtistSet(artistNames(original.artistNames))
        let found = expandedArtistSet(artistNames(artist))
        if !wanted.isEmpty && !found.isEmpty {
            let artistMatched = !wanted.isDisjoint(with: found) || wanted.contains { w in
                found.contains { f in (w.count >= 2 && f.contains(w)) || (f.count >= 2 && w.contains(f)) }
            }
            if !artistMatched {
                guard allowCrossScriptArtist,
                      let src = original.platformSong?.source, !src.platform.hasOfficialAudioStream,
                      hasCJK(original.artistNames) != hasCJK(artist) else { return false }
                let albumMatched = !album.isEmpty && !original.album.name.isEmpty
                    && sameTitle(original.album.name, album)
                let tightDuration = original.durationMS > 0 && durationMS > 0
                    && abs(Double(original.durationMS) - durationMS) <= 3_000
                guard albumMatched || tightDuration else { return false }
            }
        }
        guard original.durationMS > 0, durationMS > 0 else { return true }
        return abs(Double(original.durationMS) - durationMS) <= 10_000
    }

    nonisolated private static func hasCJK(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }

    nonisolated private static func artistNames(_ value: String) -> Set<String> {
        let separators = CharacterSet(charactersIn: "、/,，;；&")
        var names: Set<String> = []
        for part in value.components(separatedBy: separators) {
            let name = key(part)
            if !name.isEmpty { names.insert(name) }
        }
        return names
    }

    nonisolated static func strippedTitle(_ value: String) -> String {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        trimmed = trimmed.replacingOccurrences(of: #"[（(\[【][^）)\]】]*[）)\]】]"#, with: " ", options: .regularExpression)
        trimmed = trimmed.replacingOccurrences(of: #"\s*-\s*(?:live|remaster(?:ed)?(?:\s*\d*)?|acoustic|ver\.?|version|专辑版|现场版|伴奏|纯音乐).*$"#, with: "", options: [.regularExpression, .caseInsensitive])
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static let versionTags = [
        "remix", "dj", "instrumental", "karaoke", "伴奏", "纯音乐",
        "cover", "翻唱", "女声版", "男声版", "片段", "live", "现场",
        "吉他版", "钢琴版", "加快", "降调", "speedup", "slowed",
    ]

    nonisolated static func sameTitle(_ actual: String, _ candidate: String) -> Bool {
        let a = key(actual), b = key(candidate)
        if a == b { return true }
        let ba = key(strippedTitle(actual)), bb = key(strippedTitle(candidate))
        if !ba.isEmpty, ba == bb {
            let sameVersionFlags = !versionTags.contains { a.contains($0) != b.contains($0) }
            if sameVersionFlags { return true }
        }
        let (shorter, longer) = a.count <= b.count ? (a, b) : (b, a)
        guard shorter.count >= 4, longer.contains(shorter) else { return false }
        // 候选多出 remix / dj / 伴奏 / cover / live 这类版本标记时不是同一首，避免借到别的版本。
        return !versionTags.contains { longer.contains($0) && !shorter.contains($0) }
    }
}

/// 流光字体的一条色带：起止色 + 逐字取色的插值。
///
/// 以前一行歌词只拿「这一行对应的那一个颜色」，整行字是同一个色。现在每一行
/// 横跨「本行起始色 → 下一行起始色」，行内逐字取中间值，滚动时颜色既往下走、
/// 也在这一排字上流动。
struct LyricFlowRamp {
    let from: (Double, Double, Double, Double)
    let to: (Double, Double, Double, Double)

    /// smoothstep：两端更“停”在起止色上，中段才真正混在一起。
    private static func eased(_ t: Double) -> Double {
        let raw = min(1, max(0, t))
        return raw * raw * (3 - 2 * raw)
    }

    private func mixed(_ t: Double) -> (Double, Double, Double, Double) {
        let e = Self.eased(t)
        return (from.0 + (to.0 - from.0) * e,
                from.1 + (to.1 - from.1) * e,
                from.2 + (to.2 - from.2) * e,
                from.3 + (to.3 - from.3) * e)
    }

    func color(at t: Double) -> Color {
        let c = mixed(t)
        return Color(.sRGB, red: c.0, green: c.1, blue: c.2, opacity: c.3)
    }

}

extension LyricFlowRamp {
    /// 一行歌词对应的色带位置：整排字同一个颜色，上下来回走完整条色带。
    func slice(at progress: Double) -> LyricFlowSlice {
        let t = min(1, max(0, progress))
        return LyricFlowSlice(ramp: self, start: t, end: t)
    }
}

/// 一行歌词在色带上的位置（`start`…`end`，0…1）。流光只决定这一行的颜色，
/// 行内不再逐字插值，卡拉 OK 的擦亮仍按字改透明度。
struct LyricFlowSlice {
    let ramp: LyricFlowRamp
    let start: Double
    let end: Double

    init(ramp: LyricFlowRamp, start: Double, end: Double) {
        self.ramp = ramp
        self.start = min(1, max(0, start))
        self.end = min(1, max(self.start, end))
    }

    var head: Color { ramp.color(at: start) }
    var tail: Color { ramp.color(at: end) }

    func color(atFraction f: Double) -> Color {
        ramp.color(at: start + (end - start) * min(1, max(0, f)))
    }
}
