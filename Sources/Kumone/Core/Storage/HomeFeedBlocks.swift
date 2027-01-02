import Foundation

/// 推荐页的「多平台推荐」板块：五个平台各一块，开关与顺序都由设置页决定。
///
/// 键名与安卓端 `app.js` 共用同一套（`homeFeedBlocks` / `homeFeedOrder`），
/// 因此两端设置页与推荐页的顺序、开关语义必须完全一致。
enum HomeFeedBlock: String, CaseIterable, Identifiable, Hashable {
    case netease
    case qq
    case kugou
    case qishui
    case bodian
    case spotify
    case appleMusic = "applemusic"

    var id: String { rawValue }

    static let blocksKey = "homeFeedBlocks"
    static let orderKey = "homeFeedOrder"

    /// 默认顺序，也是补齐缺失项时的追加顺序。
    static let defaultOrder = "netease,qq,kugou,qishui,bodian,spotify,applemusic"

    var platform: MusicPlatform {
        switch self {
        case .netease: return .netease
        case .qq: return .qq
        case .kugou: return .kugou
        case .qishui: return .qishui
        case .bodian: return .bodian
        case .spotify: return .spotify
        case .appleMusic: return .appleMusic
        }
    }

    /// 全部板块（都是平台），顺序固定。
    static let platformBlocks: [HomeFeedBlock] = allCases

    var title: String { platform.displayName }

    static func block(for platform: MusicPlatform) -> HomeFeedBlock? {
        platformBlocks.first { $0.platform == platform }
    }

    /// 解析顺序串并自愈：丢弃未知项、去重、按 `defaultOrder` 补齐缺失项。
    static func order(_ raw: String) -> [HomeFeedBlock] {
        var seen = Set<HomeFeedBlock>()
        var result: [HomeFeedBlock] = []
        for id in raw.split(separator: ",").map(String.init) {
            guard let block = HomeFeedBlock(rawValue: id), seen.insert(block).inserted else { continue }
            result.append(block)
        }
        for block in HomeFeedBlock.allCases where !seen.contains(block) { result.append(block) }
        return result
    }

    /// 首次运行（键不存在）时的默认值：打开所有已登录的平台（至少包含当前主平台）。
    @MainActor
    static func defaultEnabled(active: MusicPlatform) -> Set<HomeFeedBlock> {
        var set: Set<HomeFeedBlock> = [block(for: active) ?? .netease]
        for saved in PlaybackSources.shared.savedAccounts() {
            if let platform = MusicPlatform(rawValue: saved.platform.rawValue),
               let block = block(for: platform) {
                set.insert(block)
            }
        }
        return set
    }

    /// 新增/登录账号时默认自动打开该平台的推荐页板块；后续用户仍可在设置页手动关闭。
    @MainActor
    static func enablePlatformForNewAccount(_ platform: MusicPlatform) {
        guard let target = block(for: platform) else { return }
        let defaults = UserDefaults.standard
        let existingRaw = defaults.string(forKey: blocksKey)
        var current = sanitized(existingRaw, active: platform)
        let inserted = current.insert(target).inserted
        if inserted || existingRaw == nil || existingRaw?.isEmpty == true {
            let ordered = order(defaults.string(forKey: orderKey) ?? defaultOrder)
            defaults.set(serialized(current, order: ordered), forKey: blocksKey)
        }
    }

    static func enabled(_ raw: String?) -> Set<HomeFeedBlock> {
        guard let raw, !raw.isEmpty else { return [] }
        return Set(raw.split(separator: ",").map(String.init).compactMap(HomeFeedBlock.init(rawValue:)))
    }

    /// 读取后按规则自愈：至少保留一个平台板块；全关时把当前主平台补回来。
    @MainActor
    static func sanitized(_ raw: String?, active: MusicPlatform) -> Set<HomeFeedBlock> {
        guard let raw, !raw.isEmpty else { return defaultEnabled(active: active) }
        var set = enabled(raw)
        if set.intersection(platformBlocks).isEmpty {
            set.insert(block(for: active) ?? .netease)
        }
        return set
    }

    /// 这是最后一个还开着的板块——关掉它推荐页就没有任何平台的推荐了，因此不允许关。
    static func isLastEnabledPlatform(_ block: HomeFeedBlock, in enabled: Set<HomeFeedBlock>) -> Bool {
        enabled.intersection(platformBlocks) == [block]
    }

    static func serialized(_ blocks: Set<HomeFeedBlock>, order: [HomeFeedBlock]) -> String {
        order.filter(blocks.contains).map(\.rawValue).joined(separator: ",")
    }

    /// 按用户设置的开关与顺序返回当前启用的平台列表（至少包含一个平台）。
    @MainActor
    static func enabledPlatforms(
        blocks rawBlocks: String?,
        order rawOrder: String,
        active: MusicPlatform
    ) -> [MusicPlatform] {
        let enabled = sanitized(rawBlocks, active: active)
        return order(rawOrder).filter(enabled.contains).map(\.platform)
    }

    @MainActor
    static func currentEnabledPlatforms(active: MusicPlatform) -> [MusicPlatform] {
        enabledPlatforms(
            blocks: UserDefaults.standard.string(forKey: blocksKey),
            order: UserDefaults.standard.string(forKey: orderKey) ?? defaultOrder,
            active: active
        )
    }
}

enum HomeFeedGrouping: String, CaseIterable, Identifiable {
    case fullScreen, ungrouped, horizontal

    static let storageKey = "homeFeedGrouping"

    var id: Self { self }

    var title: String {
        switch self {
        case .fullScreen: String(localized: "全屏分组", bundle: AppLanguage.bundle)
        case .ungrouped: String(localized: "不分组", bundle: AppLanguage.bundle)
        case .horizontal: String(localized: "横屏分组", bundle: AppLanguage.bundle)
        }
    }

    /// 未选择过分组方式时默认横屏分组；已经保存的明确选择保持不变。
    /// 回滚时把 horizontal 换回原先的 fullScreen/ungrouped 默认判定即可。
    static func resolved(_ stored: String) -> Self {
        Self(rawValue: stored) ?? .horizontal
    }
}
