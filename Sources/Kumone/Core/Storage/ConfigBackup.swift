import Foundation

/// 配置备份：纯配置 + 本地聚合歌单，不含登录凭证与设备标识。
/// 与登录数据同一套「剪贴板 JSON」搬运方式，格式 `antunes-config` v1。
/// UserDefaults 只按白名单导出，逐项以 plist 数据保存，导入时未知/类型不对的项跳过。
enum ConfigBackupService {
    static let formatID = "antunes-config"
    static let version = 1
    static let maxBytes = 20_000_000
    private static let preImportKey = "configBackup.preImport.v1"

    /// 白名单：设置页配置、均衡器、主题色、按账号板块快照。
    /// 明确排除登录凭证、设备标识（antunes.dr.* / qimei）、播放状态
    /// （音量、FM、上次播放）、缓存、一次性迁移标记与自定义简介。
    static let whitelist: [String] = [
        // 音质与缓存开关
        "settings.audioQuality", "settings.audioQualityWifi", "settings.audioQualityCellular",
        "settings.downloadQuality", "settings.qualitySplitToLossless", "settings.preferLocal",
        "settings.enableAudioCache", "settings.audioCacheSizeMB", "settings.audioCacheAutomatic",
        "settings.audioCacheLimit", "settings.preloadCount", "settings.preloadWifiOnly",
        // 界面与板块
        "settings.appearance", "settings.showHome", "settings.showFM", "settings.showLibrary",
        "settings.showExplore", "settings.showSearch", "settings.searchAutoKeyboard",
        "settings.uiFontScale", "settings.platformColors",
        "settings.customThemeColor", "settings.customThemeColorEnabled",
        "settings.accountSections.v1",
        "tabOrder", "libraryOrder", "bigCoverSectionOrder", "startTab",
        "safariTabBar", "verticalTabBar", "solidTabBar", "dualPlayerBar",
        "tabBarShowsLabels", "bottomBarIconWeight", "bottomBarLyrics", "lyricBarAlignment",
        "collectionCoverStyle", "collectionCoverStyleLandscape", "libraryLayoutStyle",
        "libraryGlass", "customGlass", "libraryWallpaper", "libraryWallpaperAllTabs",
        "libraryWallpaperLandscape", "allLikedInCreated", "downloadSortOrder",
        "libraryShowsCloud", "libraryShowsCollectedPlaylists", "libraryShowsCollections",
        "libraryShowsCreatedPlaylists", "libraryShowsDaily", "libraryShowsDownloads",
        "libraryShowsLiked", "libraryShowsLocalPlaylists", "libraryShowsOtherAccountsPlaylists",
        "libraryShowsRank", "libraryShowsRecents",
        "showQuickAccount", "showQuickMessages", "showQuickSearch", "touchFeedback",
        "carPlayEnabled", "playlistActionHidden",
        // 播放器与歌词
        "settings.nowPlayingMode", "settings.landscapeNowPlayingStyle",
        "settings.landscapeAutoNowPlaying", "settings.keepPlayerScreenOn",
        "player.motionCoverEnabled", "player.miniPlayerProgressEnabled",
        "player.miniPlayerTrackButtonsEnabled", "player.miniPlayerLyricsEnabled",
        "player.lockScreenArtworkEnabled", "player.systemPlayerLyricsEnabled",
        "player.appleMusicPlayerEnabled", "player.chorusDisplayMode",
        "player.bottomActions", "player.bottomLiquidButtons",
        "player.appleMusicShowsLyrics", "player.artworkFlow",
        "settings.openAlbumOnArtworkClick", "settings.showLyricsTranslation",
        "settings.showLyricsTimeLine", "settings.lyricsAnnotation", "settings.verbatimLyrics",
        "settings.lyricsScale", "settings.lyricsAlignment", "settings.hideTransportWhilePlaying",
        "settings.lyricsFontName", "settings.lyricsFontDisplayName",
        "settings.lyricProgressFillEnabled", "settings.lyricProgressFillOpacity",
        "settings.resolveWatchdogSeconds", "settings.playerCustomInk.v1",
        "settings.lyricsColor", "settings.lyricsFlow", "settings.lyricsFlowFrom",
        "settings.lyricsFlowTo", "settings.lyricsColorLight", "settings.lyricsColorDark",
        "settings.showMainWindowAmbientBackground", "settings.mainWindowAmbientBackgroundIntensity",
        // 行为
        "settings.durationReportEnabled", "settings.durationReportNetease",
        "settings.durationReportQQ", "settings.durationReportQishui", "settings.durationReportKugou",
        "settings.force120Hz", "settings.showLikedInCreatedPlaylists",
        "settings.automixEnabled", "settings.automixTransitions", "settings.automixOrder",
        "settings.automixStems", "settings.loudnessCompensation",
        "settings.allowConcurrentPlayback", "settings.autoResumeOnLaunch",
        "settings.autoResumeSkipsUserPause", "settings.showDesktopLyrics",
        "settings.showMenuBarPlayer",
        "mix.enabled", "mix.mode", "mix.seconds", "mix.curve", "mix.cut",
        "mix.confidence", "mix.fallback", "mix.streams", "mix.tempo", "mix.bars", "mix.skip",
        // 均衡器
        "settings.soundEffectPreset", "settings.customEqualizerGains",
        "settings.savedEqualizerPresets",
    ]

    struct Payload: Codable {
        let format: String
        let version: Int
        let exportedAt: Date
        let appVersion: String
        /// key -> plist 编码的单个 UserDefaults 值
        let values: [String: Data]
        let localPlaylists: [LocalPlaylist]
    }

    struct Summary {
        let exportedAt: Date
        let appVersion: String
        let valueCount: Int
        let playlistCount: Int
        let equalizerPresetCount: Int
    }

    enum Failure: LocalizedError {
        case invalid
        case noPreImportBackup
        var errorDescription: String? {
            switch self {
            case .invalid: return "剪贴板中没有有效的 Antunes 配置备份，或数据版本不受支持。"
            case .noPreImportBackup: return "没有可回滚的导入前备份。"
            }
        }
    }

    @MainActor
    static func exportText() throws -> String {
        let defaults = UserDefaults.standard
        var values: [String: Data] = [:]
        for key in whitelist {
            guard let value = defaults.object(forKey: key),
                  let data = try? PropertyListSerialization.data(
                    fromPropertyList: value, format: .binary, options: 0) else { continue }
            values[key] = data
        }
        let payload = Payload(
            format: formatID, version: version, exportedAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            values: values,
            localPlaylists: (try? LocalPlaylistStore.shared.exportForSync()) ?? []
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }

    private static func decode(_ text: String) -> Payload? {
        guard text.utf8.count <= maxBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: Data(text.utf8)),
              payload.format == formatID, payload.version == version else { return nil }
        return payload
    }

    /// 只解析不写入，供导入前预览。
    static func preview(_ text: String) -> Summary? {
        guard let payload = decode(text) else { return nil }
        var presetCount = 0
        if let data = payload.values["settings.savedEqualizerPresets"],
           let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            // 方案以 Data 形式存于 UserDefaults，内层是 JSON 数组。
            if let inner = raw as? Data,
               let list = try? JSONSerialization.jsonObject(with: inner) as? [Any] {
                presetCount = list.count
            } else if let list = raw as? [Any] {
                presetCount = list.count
            }
        }
        return Summary(
            exportedAt: payload.exportedAt, appVersion: payload.appVersion,
            valueCount: payload.values.count,
            playlistCount: payload.localPlaylists.filter { !$0.deleted }.count,
            equalizerPresetCount: presetCount
        )
    }

    /// 导入：先把当前配置存为「导入前备份」可回滚，再按白名单覆盖，
    /// 本地聚合歌单走现有合并逻辑（不覆盖删除）。返回实际写入的配置项数。
    /// 生效需重启 App（@AppStorage 与 SettingsManager 混用）。
    @MainActor
    @discardableResult
    static func importText(_ text: String, savePreImportBackup: Bool = true) throws -> Int {
        guard let payload = decode(text) else { throw Failure.invalid }
        if savePreImportBackup, let current = try? exportText() {
            UserDefaults.standard.set(current, forKey: preImportKey)
        }
        let allowed = Set(whitelist)
        var applied = 0
        for (key, data) in payload.values where allowed.contains(key) {
            guard let value = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) else { continue }
            UserDefaults.standard.set(value, forKey: key)
            applied += 1
        }
        if !payload.localPlaylists.isEmpty {
            try LocalPlaylistStore.shared.mergeRemote([payload.localPlaylists])
        }
        return applied
    }

    @MainActor
    @discardableResult
    static func rollbackPreImport() throws -> Int {
        guard let text = UserDefaults.standard.string(forKey: preImportKey) else {
            throw Failure.noPreImportBackup
        }
        return try importText(text, savePreImportBackup: false)
    }
}
