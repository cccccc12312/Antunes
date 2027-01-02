import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Portable settings configuration (pure native Settings switches/values only).
/// Excludes credentials/cookies, custom wallpapers, custom fonts, custom audio sources,
/// caches, downloads, and account-bound UID lists.
enum SettingsConfigTransfer {
    static let appIdentifier = "Antunes"
    static let currentSchemaVersion = 1
    static let defaultFilename = "Antunes-Config"

    enum TransferError: LocalizedError {
        case invalidFormat
        case unsupportedVersion(Int)
        case emptySettings

        var errorDescription: String? {
            switch self {
            case .invalidFormat:
                return String(localized: "配置文件格式无效，请选择由 Antunes 导出的 JSON 配置文件。", bundle: AppLanguage.bundle)
            case .unsupportedVersion(let version):
                return String(localized: "配置文件版本（v\(version)）高于当前应用，请更新 Antunes 后再导入。", bundle: AppLanguage.bundle)
            case .emptySettings:
                return String(localized: "配置文件中没有可应用的设置项。", bundle: AppLanguage.bundle)
            }
        }
    }

    enum ConfigValue: Codable, Equatable {
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case strings([String])
        case doubles([Double])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let v = try? container.decode(Bool.self) { self = .bool(v); return }
            if let v = try? container.decode(Int.self) { self = .int(v); return }
            if let v = try? container.decode(Double.self) { self = .double(v); return }
            if let v = try? container.decode(String.self) { self = .string(v); return }
            if let v = try? container.decode([String].self) { self = .strings(v); return }
            if let v = try? container.decode([Double].self) { self = .doubles(v); return }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported config value")
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .bool(let v): try container.encode(v)
            case .int(let v): try container.encode(v)
            case .double(let v): try container.encode(v)
            case .string(let v): try container.encode(v)
            case .strings(let v): try container.encode(v)
            case .doubles(let v): try container.encode(v)
            }
        }

        var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
        var intValue: Int? {
            switch self {
            case .int(let v): return v
            case .double(let v) where v.isFinite: return Int(v.rounded())
            default: return nil
            }
        }
        var doubleValue: Double? {
            switch self {
            case .double(let v) where v.isFinite: return v
            case .int(let v): return Double(v)
            default: return nil
            }
        }
        var stringValue: String? { if case .string(let v) = self { return v }; return nil }
        var stringsValue: [String]? { if case .strings(let v) = self { return v }; return nil }
        var doublesValue: [Double]? {
            switch self {
            case .doubles(let v): return v
            default: return nil
            }
        }
    }

    struct Payload: Codable {
        let app: String
        let schemaVersion: Int
        let platform: String
        let exportedAt: String
        let settings: [String: ConfigValue]
    }

    @MainActor
    static func exportData() throws -> Data {
        let s = SettingsManager.shared
        let d = UserDefaults.standard
        var map: [String: ConfigValue] = [:]

        // Playback & Audio
        map["playbackSource"] = .string(PlaybackSources.shared.mode.rawValue)
        map["audioQuality"] = .string(s.audioQuality.rawValue)
        map["audioQualityWifi"] = .string(s.audioQualityWifi.rawValue)
        map["audioQualityCellular"] = .string(s.audioQualityCellular.rawValue)
        map["downloadQuality"] = .string(s.downloadQuality.rawValue)
        map["preferLocal"] = .bool(s.preferLocal)
        map["preloadCount"] = .int(s.preloadCount)
        map["preloadWifiOnly"] = .bool(s.preloadWifiOnly)
        map["autoResumeOnLaunch"] = .bool(s.autoResumeOnLaunch)
        map["autoResumeSkipsUserPause"] = .bool(s.autoResumeSkipsUserPause)
        map["allowConcurrentPlayback"] = .bool(s.allowConcurrentPlayback)
        map["soundEffectPreset"] = .string(s.soundEffectPreset.rawValue)
        map["customEqualizerGains"] = .doubles(s.customEqualizerGains.map(Double.init))

        // AutoMix (MobileMix)
        map["mix.enabled"] = .bool(d.bool(forKey: "mix.enabled"))
        map["mix.mode"] = .string(d.string(forKey: "mix.mode") ?? "smart")
        map["mix.bars"] = .int(d.object(forKey: "mix.bars") as? Int ?? 8)
        map["mix.cut"] = .int(d.object(forKey: "mix.cut") as? Int ?? 4)
        map["mix.seconds"] = .double(d.object(forKey: "mix.seconds") as? Double ?? 8.0)
        map["mix.curve"] = .string(d.string(forKey: "mix.curve") ?? "equalPower")
        map["mix.tempo"] = .bool(d.object(forKey: "mix.tempo") as? Bool ?? true)
        map["mix.maxRate"] = .double(d.object(forKey: "mix.maxRate") as? Double ?? 5.0)
        map["mix.skip"] = .bool(d.object(forKey: "mix.skip") as? Bool ?? true)
        map["mix.confidence"] = .double(d.object(forKey: "mix.confidence") as? Double ?? 0.42)
        map["mix.streams"] = .bool(d.object(forKey: "mix.streams") as? Bool ?? true)
        map["mix.fallback"] = .string(d.string(forKey: "mix.fallback") ?? "crossfade")

        // Appearance (no custom wallpaper images or local font files)
        map["appearance"] = .string(s.appearance.rawValue)
        map["libraryLayoutStyle"] = .string(d.string(forKey: "libraryLayoutStyle") ?? "list")
        map["libraryGlass"] = .bool(d.bool(forKey: "libraryGlass"))
        map["customGlass"] = .bool(d.bool(forKey: "customGlass"))
        map["customGlassStrength"] = .double(d.object(forKey: "customGlassStrength") as? Double ?? 0.12)
        map["libraryWallpaperAllTabs"] = .bool(d.bool(forKey: "libraryWallpaperAllTabs"))
        map["platformColors"] = .bool(s.platformColors)
        map["ambientBackground"] = .bool(s.showMainWindowAmbientBackground)
        map["ambientBackgroundIntensity"] = .double(s.mainWindowAmbientBackgroundIntensity)
        map["uiFontScale"] = .double(s.uiFontScale)

        // Tab Bar & Sections
        map["dualPlayerBar"] = .bool(d.bool(forKey: "dualPlayerBar"))
        map["verticalTabBar"] = .bool(d.bool(forKey: "verticalTabBar"))
        map["solidTabBar"] = .bool(d.bool(forKey: "solidTabBar"))
        map["safariTabBar"] = .bool(d.bool(forKey: "safariTabBar"))
        map["bottomBarLyrics"] = .bool(d.object(forKey: "bottomBarLyrics") as? Bool ?? true)
        map["bottomBarIconWeight"] = .string(d.string(forKey: "bottomBarIconWeight") ?? "thin")
        map["tabBarShowsLabels"] = .bool(d.bool(forKey: "tabBarShowsLabels"))
        map["lyricBarAlignment"] = .string(d.string(forKey: "lyricBarAlignment") ?? "center")
        map["miniPlayerProgressEnabled"] = .bool(s.miniPlayerProgressEnabled)
        map["miniPlayerTrackButtonsEnabled"] = .bool(s.miniPlayerTrackButtonsEnabled)
        map["miniPlayerLyricsEnabled"] = .bool(s.miniPlayerLyricsEnabled)
        map["showHome"] = .bool(s.showHome)
        map["showExplore"] = .bool(s.showExplore)
        map["showFM"] = .bool(s.showFM)
        map["showSearch"] = .bool(s.showSearch)
        map["showLibrary"] = .bool(s.showLibrary)
        map["tabOrder"] = .string(d.string(forKey: "tabOrder") ?? "home,explore,fm,search,library")
        map["homeFeedBlocks"] = .string(d.string(forKey: HomeFeedBlock.blocksKey) ?? "")
        map["homeFeedOrder"] = .string(d.string(forKey: HomeFeedBlock.orderKey) ?? HomeFeedBlock.defaultOrder)
        map["homeFeedGrouping"] = .string(d.string(forKey: HomeFeedGrouping.storageKey) ?? "")
        map["libraryOrder"] = .string(d.string(forKey: "libraryOrder") ?? "liked,localPlaylists,daily,recents,collections,downloads,cloud,rank")
        map["libraryShowsLiked"] = .bool(d.object(forKey: "libraryShowsLiked") as? Bool ?? true)
        map["libraryShowsLocalPlaylists"] = .bool(d.object(forKey: "libraryShowsLocalPlaylists") as? Bool ?? true)
        map["libraryShowsDaily"] = .bool(d.object(forKey: "libraryShowsDaily") as? Bool ?? true)
        map["libraryShowsRecents"] = .bool(d.object(forKey: "libraryShowsRecents") as? Bool ?? true)
        map["libraryShowsRank"] = .bool(d.object(forKey: "libraryShowsRank") as? Bool ?? true)
        map["libraryShowsCollections"] = .bool(d.object(forKey: "libraryShowsCollections") as? Bool ?? true)
        map["libraryShowsDownloads"] = .bool(d.object(forKey: "libraryShowsDownloads") as? Bool ?? true)
        map["libraryShowsCloud"] = .bool(d.object(forKey: "libraryShowsCloud") as? Bool ?? true)
        map["libraryShowsCreatedPlaylists"] = .bool(d.object(forKey: "libraryShowsCreatedPlaylists") as? Bool ?? true)
        map["libraryShowsCollectedPlaylists"] = .bool(d.object(forKey: "libraryShowsCollectedPlaylists") as? Bool ?? true)
        map["showLikedInCreated"] = .bool(s.showLikedInCreated)
        map["libraryShowsOtherAccountsPlaylists"] = .bool(d.bool(forKey: "libraryShowsOtherAccountsPlaylists"))
        map["showQuickAccount"] = .bool(d.object(forKey: "showQuickAccount") as? Bool ?? true)
        map["showQuickSearch"] = .bool(d.object(forKey: "showQuickSearch") as? Bool ?? true)
        map["showQuickMessages"] = .bool(d.object(forKey: "showQuickMessages") as? Bool ?? true)

        // Player & Playlist Style
        map["motionCoverEnabled"] = .bool(s.motionCoverEnabled)
        map["appleMusicPlayerEnabled"] = .bool(s.appleMusicPlayerEnabled)
        map["chorusDisplayMode"] = .string(s.chorusDisplayMode.rawValue)
        map["playerBottomActions"] = .strings(s.playerBottomActions.map(\.rawValue))
        map["playerBottomLiquidButtons"] = .bool(s.playerBottomLiquidButtons)
        map["lockScreenArtworkEnabled"] = .bool(s.lockScreenArtworkEnabled)
        map["systemPlayerLyricsEnabled"] = .bool(s.systemPlayerLyricsEnabled)
        map["hideTransportWhilePlaying"] = .bool(s.hideTransportWhilePlaying)
        map["collectionCoverStyle"] = .string(d.string(forKey: "collectionCoverStyle") ?? "gradient")
        map["collectionCoverStyleLandscape"] = .string(d.string(forKey: "collectionCoverStyleLandscape") ?? "coverFlow")
        map["showLyricsTranslation"] = .bool(s.showLyricsTranslation)
        map["lyricsSimplified"] = .bool(s.lyricsSimplified)
        map["lyricsAnnotation"] = .string(s.lyricsAnnotation.rawValue)
        map["verbatimLyrics"] = .bool(s.verbatimLyrics)
        map["lyricsScale"] = .double(s.lyricsScale)
        map["lyricsAlignment"] = .string(s.lyricsAlignment.rawValue)
        map["lyricsColor"] = .string(s.lyricsColor)
        map["playerCustomInk"] = .bool(s.playerCustomInk)
        map["lyricsFlowEnabled"] = .bool(s.lyricsFlowEnabled)
        map["lyricsFlowFrom"] = .string(s.lyricsFlowFrom)
        map["lyricsFlowTo"] = .string(s.lyricsFlowTo)
        map["showLyricsTimeLine"] = .bool(s.showLyricsTimeLine)

        // General
        map["appLanguage"] = .string(s.appLanguage.rawValue)
        map["touchFeedback"] = .bool(d.bool(forKey: "touchFeedback"))
        map["musicHapticsEnabled"] = .bool(s.musicHapticsEnabled)
        map["musicHapticsMode"] = .string(s.musicHapticsMode.rawValue)
        map["musicHapticsIntensity"] = .string(s.musicHapticsIntensity.rawValue)
        map["force120Hz"] = .bool(s.force120Hz)
        map["searchAutoKeyboard"] = .bool(s.searchAutoKeyboard)
        map["keepPlayerScreenOn"] = .bool(s.keepPlayerScreenOn)
        map["startTab"] = .string(d.string(forKey: "startTab") ?? "library")
        map["carPlayEnabled"] = .bool(d.object(forKey: "carPlayEnabled") as? Bool ?? true)
        map["durationReportEnabled"] = .bool(s.durationReportEnabled)
        map["durationReportNetease"] = .bool(s.durationReportNetease)
        map["durationReportQQ"] = .bool(s.durationReportQQ)
        map["durationReportQishui"] = .bool(s.durationReportQishui)
        map["durationReportKugou"] = .bool(s.durationReportKugou)

        let payload = Payload(
            app: appIdentifier,
            schemaVersion: currentSchemaVersion,
            platform: "ios",
            exportedAt: ISO8601DateFormatter().string(from: Date()),
            settings: map
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    @MainActor
    @discardableResult
    static func importData(_ data: Data) throws -> Int {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw TransferError.invalidFormat
        }
        guard payload.app == appIdentifier else { throw TransferError.invalidFormat }
        guard payload.schemaVersion >= 1, payload.schemaVersion <= currentSchemaVersion else {
            throw TransferError.unsupportedVersion(payload.schemaVersion)
        }
        guard !payload.settings.isEmpty else { throw TransferError.emptySettings }

        let s = SettingsManager.shared
        let d = UserDefaults.standard
        let m = payload.settings
        var applied = 0

        func applyBool(_ key: String, _ apply: (Bool) -> Void) {
            if let v = m[key]?.boolValue { apply(v); applied += 1 }
        }
        func applyInt(_ key: String, range: ClosedRange<Int>, _ apply: (Int) -> Void) {
            if let v = m[key]?.intValue { apply(min(max(v, range.lowerBound), range.upperBound)); applied += 1 }
        }
        func applyDouble(_ key: String, range: ClosedRange<Double>, _ apply: (Double) -> Void) {
            if let v = m[key]?.doubleValue { apply(min(max(v, range.lowerBound), range.upperBound)); applied += 1 }
        }
        func applyString(_ key: String, allowed: Set<String>? = nil, _ apply: (String) -> Void) {
            if let v = m[key]?.stringValue {
                if let allowed, !allowed.contains(v) { return }
                apply(v); applied += 1
            }
        }

        // Playback & Audio
        applyString("playbackSource") { raw in
            if let mode = PlaybackSources.Mode(rawValue: raw) {
                PlaybackSources.shared.setImportedDefaultMode(mode)
            }
        }
        applyString("audioQuality") { if let q = AudioQuality(rawValue: $0) { s.audioQuality = q } }
        applyString("audioQualityWifi") { if let q = AudioQuality(rawValue: $0) { s.audioQualityWifi = q } }
        applyString("audioQualityCellular") { if let q = AudioQuality(rawValue: $0) { s.audioQualityCellular = q } }
        applyString("downloadQuality") { if let q = AudioQuality(rawValue: $0) { s.downloadQuality = q } }
        applyBool("preferLocal") { s.preferLocal = $0 }
        applyInt("preloadCount", range: 1...20) { s.preloadCount = $0 }
        applyBool("preloadWifiOnly") { s.preloadWifiOnly = $0 }
        applyBool("autoResumeOnLaunch") { s.autoResumeOnLaunch = $0 }
        applyBool("autoResumeSkipsUserPause") { s.autoResumeSkipsUserPause = $0 }
        #if os(iOS)
        applyBool("allowConcurrentPlayback") { s.setConcurrentPlayback($0) }
        #endif
        if let gains = m["customEqualizerGains"]?.doublesValue, !gains.isEmpty {
            s.applyCustomEqualizerGains(gains.map(Float.init))
            applied += 1
        }
        applyString("soundEffectPreset") { if let p = SoundEffectPreset(rawValue: $0) { s.soundEffectPreset = p } }

        // AutoMix
        applyBool("mix.enabled") { d.set($0, forKey: "mix.enabled") }
        applyString("mix.mode", allowed: ["smart", "fixed"]) { d.set($0, forKey: "mix.mode") }
        applyInt("mix.bars", range: 1...32) { d.set($0, forKey: "mix.bars") }
        applyInt("mix.cut", range: 0...16) { d.set($0, forKey: "mix.cut") }
        applyDouble("mix.seconds", range: 1...30) { d.set($0, forKey: "mix.seconds") }
        applyString("mix.curve", allowed: ["equalPower", "smooth", "linear"]) { d.set($0, forKey: "mix.curve") }
        applyBool("mix.tempo") { d.set($0, forKey: "mix.tempo") }
        applyDouble("mix.maxRate", range: 0...25) { d.set($0, forKey: "mix.maxRate") }
        applyBool("mix.skip") { d.set($0, forKey: "mix.skip") }
        applyDouble("mix.confidence", range: 0...1) { d.set($0, forKey: "mix.confidence") }
        applyBool("mix.streams") { d.set($0, forKey: "mix.streams") }
        applyString("mix.fallback", allowed: ["crossfade", "cut", "none"]) { d.set($0, forKey: "mix.fallback") }

        // Appearance
        applyString("appearance") { if let a = AppAppearance(rawValue: $0) { s.appearance = a } }
        applyString("libraryLayoutStyle", allowed: ["list", "bigCover"]) { d.set($0, forKey: "libraryLayoutStyle") }
        applyBool("libraryGlass") { d.set($0, forKey: "libraryGlass") }
        applyBool("customGlass") { d.set($0, forKey: "customGlass") }
        applyDouble("customGlassStrength", range: 0...1) { d.set($0, forKey: "customGlassStrength") }
        applyBool("libraryWallpaperAllTabs") { d.set($0, forKey: "libraryWallpaperAllTabs") }
        applyBool("platformColors") { s.platformColors = $0 }
        applyBool("ambientBackground") { s.showMainWindowAmbientBackground = $0 }
        applyDouble("ambientBackgroundIntensity", range: SettingsManager.mainWindowAmbientBackgroundIntensityRange) {
            s.mainWindowAmbientBackgroundIntensity = $0
        }
        applyDouble("uiFontScale", range: 0.8...1.35) { s.uiFontScale = $0 }

        // Tab Bar & Sections
        applyBool("dualPlayerBar") {
            d.set($0, forKey: "dualPlayerBar")
            #if os(iOS)
            DualPlayback.shared.configure($0)
            #endif
        }
        applyBool("verticalTabBar") { d.set($0, forKey: "verticalTabBar") }
        applyBool("solidTabBar") { d.set($0, forKey: "solidTabBar") }
        applyBool("safariTabBar") { d.set($0, forKey: "safariTabBar") }
        applyBool("bottomBarLyrics") { d.set($0, forKey: "bottomBarLyrics") }
        applyString("bottomBarIconWeight", allowed: ["ultraLight", "thin", "regular", "medium", "semibold", "bold"]) {
            d.set($0, forKey: "bottomBarIconWeight")
        }
        applyBool("tabBarShowsLabels") { d.set($0, forKey: "tabBarShowsLabels") }
        applyString("lyricBarAlignment", allowed: ["leading", "center", "trailing", "left", "right"]) {
            d.set($0, forKey: "lyricBarAlignment")
        }
        applyBool("miniPlayerProgressEnabled") { s.miniPlayerProgressEnabled = $0 }
        applyBool("miniPlayerTrackButtonsEnabled") { s.miniPlayerTrackButtonsEnabled = $0 }
        applyBool("miniPlayerLyricsEnabled") { s.miniPlayerLyricsEnabled = $0 }
        applyBool("showHome") { s.showHome = $0 }
        applyBool("showExplore") { s.showExplore = $0 }
        applyBool("showFM") { s.showFM = $0 }
        applyBool("showSearch") { s.showSearch = $0 }
        applyBool("showLibrary") { s.showLibrary = $0 }
        applyString("tabOrder") { d.set($0, forKey: "tabOrder") }
        applyString("homeFeedBlocks") { d.set($0, forKey: HomeFeedBlock.blocksKey) }
        applyString("homeFeedOrder") { d.set($0, forKey: HomeFeedBlock.orderKey) }
        applyString("homeFeedGrouping") { d.set($0, forKey: HomeFeedGrouping.storageKey) }
        applyString("libraryOrder") { d.set($0, forKey: "libraryOrder") }
        applyBool("libraryShowsLiked") { d.set($0, forKey: "libraryShowsLiked") }
        applyBool("libraryShowsLocalPlaylists") { d.set($0, forKey: "libraryShowsLocalPlaylists") }
        applyBool("libraryShowsDaily") { d.set($0, forKey: "libraryShowsDaily") }
        applyBool("libraryShowsRecents") { d.set($0, forKey: "libraryShowsRecents") }
        applyBool("libraryShowsRank") { d.set($0, forKey: "libraryShowsRank") }
        applyBool("libraryShowsCollections") { d.set($0, forKey: "libraryShowsCollections") }
        applyBool("libraryShowsDownloads") { d.set($0, forKey: "libraryShowsDownloads") }
        applyBool("libraryShowsCloud") { d.set($0, forKey: "libraryShowsCloud") }
        applyBool("libraryShowsCreatedPlaylists") { d.set($0, forKey: "libraryShowsCreatedPlaylists") }
        applyBool("libraryShowsCollectedPlaylists") { d.set($0, forKey: "libraryShowsCollectedPlaylists") }
        applyBool("showLikedInCreated") { s.showLikedInCreated = $0 }
        applyBool("libraryShowsOtherAccountsPlaylists") { d.set($0, forKey: "libraryShowsOtherAccountsPlaylists") }
        applyBool("showQuickAccount") { d.set($0, forKey: "showQuickAccount") }
        applyBool("showQuickSearch") { d.set($0, forKey: "showQuickSearch") }
        applyBool("showQuickMessages") { d.set($0, forKey: "showQuickMessages") }

        // Player & Playlist Style
        applyBool("motionCoverEnabled") { s.motionCoverEnabled = $0 }
        applyBool("appleMusicPlayerEnabled") { s.appleMusicPlayerEnabled = $0 }
        applyString("chorusDisplayMode") { if let c = ChorusDisplayMode(rawValue: $0) { s.chorusDisplayMode = c } }
        if let actions = m["playerBottomActions"]?.stringsValue {
            s.playerBottomActions = PlayerBottomAction.normalize(actions)
            applied += 1
        }
        applyBool("playerBottomLiquidButtons") { s.playerBottomLiquidButtons = $0 }
        applyBool("lockScreenArtworkEnabled") { s.lockScreenArtworkEnabled = $0 }
        applyBool("systemPlayerLyricsEnabled") { s.systemPlayerLyricsEnabled = $0 }
        applyBool("hideTransportWhilePlaying") { s.hideTransportWhilePlaying = $0 }
        applyString("collectionCoverStyle", allowed: ["classic", "gradient", "gradientDimmed"]) {
            d.set($0, forKey: "collectionCoverStyle")
        }
        applyString("collectionCoverStyleLandscape", allowed: ["classic", "coverFlow", "flow"]) {
            d.set($0, forKey: "collectionCoverStyleLandscape")
        }
        applyBool("showLyricsTranslation") { s.showLyricsTranslation = $0 }
        applyBool("lyricsSimplified") { s.lyricsSimplified = $0 }
        applyString("lyricsAnnotation") { if let a = LyricsAnnotation(rawValue: $0) { s.lyricsAnnotation = a } }
        applyBool("verbatimLyrics") { s.verbatimLyrics = $0 }
        applyDouble("lyricsScale", range: 0.75...1.6) { s.lyricsScale = $0 }
        applyString("lyricsAlignment") { if let a = LyricsAlignment(rawValue: $0) { s.lyricsAlignment = a } }
        applyString("lyricsColor") { s.lyricsColor = $0 }
        applyBool("playerCustomInk") { s.playerCustomInk = $0 }
        applyBool("lyricsFlowEnabled") { s.lyricsFlowEnabled = $0 }
        applyString("lyricsFlowFrom") { s.lyricsFlowFrom = $0 }
        applyString("lyricsFlowTo") { s.lyricsFlowTo = $0 }
        applyBool("showLyricsTimeLine") { s.showLyricsTimeLine = $0 }

        // General
        applyString("appLanguage") { if let lang = AppLanguage(rawValue: $0) { s.appLanguage = lang } }
        applyBool("touchFeedback") { d.set($0, forKey: "touchFeedback") }
        applyBool("musicHapticsEnabled") { s.musicHapticsEnabled = $0 }
        applyString("musicHapticsMode") { if let hm = MusicHapticsMode(rawValue: $0) { s.musicHapticsMode = hm } }
        applyString("musicHapticsIntensity") { if let hi = MusicHapticsIntensity(rawValue: $0) { s.musicHapticsIntensity = hi } }
        applyBool("force120Hz") { s.force120Hz = $0 }
        applyBool("searchAutoKeyboard") { s.searchAutoKeyboard = $0 }
        applyBool("keepPlayerScreenOn") { s.keepPlayerScreenOn = $0 }
        applyString("startTab", allowed: ["auto", "home", "explore", "fm", "search", "library"]) {
            d.set($0, forKey: "startTab")
        }
        applyBool("carPlayEnabled") { d.set($0, forKey: "carPlayEnabled") }
        applyBool("durationReportEnabled") { s.durationReportEnabled = $0 }
        applyBool("durationReportNetease") { s.durationReportNetease = $0 }
        applyBool("durationReportQQ") { s.durationReportQQ = $0 }
        applyBool("durationReportQishui") { s.durationReportQishui = $0 }
        applyBool("durationReportKugou") { s.durationReportKugou = $0 }

        guard applied > 0 else { throw TransferError.emptySettings }
        s.applyImportedDefaultSectionSnapshot()
        return applied
    }
}

struct AntunesConfigDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
