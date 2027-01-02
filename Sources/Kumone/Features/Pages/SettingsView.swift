import SwiftUI
import Combine
import UniformTypeIdentifiers

#if os(iOS)
    @MainActor
    struct SettingsSheet: View {
    @AppStorage("customGlass") private var customGlass = false
    var titleDisplayMode: NavigationBarItem.TitleDisplayMode = .automatic
    @SceneStorage("settings.navigation.v1") private var savedPath = Data()

    var body: some View {
        SettingsNavigation(titleDisplayMode: titleDisplayMode, savedPath: $savedPath)
    }
}

// 每次打开抽屉只恢复一次。导航过程只读写内存路径，窗口快照不反向驱动正在进行的转场。
private final class SettingsNavigationState: ObservableObject {
    @Published var path: [SettingsView.SettingsPage]

    init(snapshot: Data) {
        path = (try? JSONDecoder().decode([SettingsView.SettingsPage].self, from: snapshot)) ?? []
    }

    func snapshot() -> Data? {
        // 搜索定位仅首次生效。重新打开时由各分类原有的滚动位置恢复逻辑接管。
        let pages = path.map { page -> SettingsView.SettingsPage in
            if case .category(let category, _) = page { return .category(category, nil) }
            return page
        }
        return try? JSONEncoder().encode(pages)
    }
}

@MainActor
private struct SettingsNavigation: View {
    @AppStorage("customGlass") private var customGlass = false
    let titleDisplayMode: NavigationBarItem.TitleDisplayMode
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openDestination) private var openDestination
    @Binding private var savedPath: Data
    @StateObject private var navigation: SettingsNavigationState

    init(titleDisplayMode: NavigationBarItem.TitleDisplayMode, savedPath: Binding<Data>) {
        self.titleDisplayMode = titleDisplayMode
        _savedPath = savedPath
        _navigation = StateObject(wrappedValue: SettingsNavigationState(snapshot: savedPath.wrappedValue))
    }

    private var resolvedRootTitleDisplayMode: NavigationBarItem.TitleDisplayMode {
        if #unavailable(iOS 17.0), titleDisplayMode != .inline {
            return .large
        }
        return titleDisplayMode
    }

    var body: some View {
        NavigationStack(path: $navigation.path) {
            SettingsHome()
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(resolvedRootTitleDisplayMode)
                .modifier(IOS16LargeTitleRootModifier(enabled: titleDisplayMode != .inline))
                .toolbar {
                    if #available(iOS 26.0, *), customGlass {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { dismiss() }
                                .padding(.horizontal, 14)
                                .frame(height: 40)
                                .background { AnyuGlassSurface(shape: Capsule()) }
                        }
                        .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { dismiss() }
                        }
                    }
                }
                .navigationDestination(for: SettingsView.SettingsPage.self) { page in
                    Group {
                        switch page {
                        case .category(let category, let target):
                            SettingsView(category: category, searchTarget: target)
                                .navigationTitle(L(category.rawValue))
                                .navigationBarTitleDisplayMode(.inline)
                        case .storage:
                            StorageSpaceView {
                                dismiss()
                                openDestination(.downloaded)
                            }
                            .background(SettingsScrollPosition(key: "settings.storage.scrollY"))
                        case .autoMix:
                            MobileMixSettings()
                        case .bottomActions:
                            PlayerBottomActionsSettingsView()
                        case .soundEffects:
                            SoundEffectsPage()
                                .background(SettingsScrollPosition(key: "settings.SoundEffectsPage.scrollY"))
                        case .about:
                            AboutView()
                                .background(SettingsScrollPosition(key: "settings.AboutView.scrollY"))
                        }
                    }
                    .modifier(IOS16SettingsSubpageNavBarModifier())
                }
        }
        .onChange(of: navigation.path) { _ in
            guard let data = navigation.snapshot(), data != savedPath else { return }
            savedPath = data
        }
        // 设置抽屉也是「场景」之一：横屏同样去掉系统顶栏底色，只留自建渐进模糊。
        .progressiveTopBarInLandscape()
    }
}
#endif


fileprivate enum SettingsCategory: String, CaseIterable, Codable {
    case accounts = "账号管理"
    case playback = "播放与音效"
    case sources = "音源管理"
    case appearance = "主页外观与壁纸"
    case sections = "底栏与板块"
    case player = "播放器与歌单风格"
    case general = "通用"
    case storage = "存储空间"
    case about = "关于"

    #if os(iOS)
    var icon: (symbol: String, color: Color) {
        switch self {
        case .accounts: return ("person.crop.circle.fill", .blue)
        case .playback: return ("music.note", .pink)
        case .sources: return ("antenna.radiowaves.left.and.right", .orange)
        case .player: return ("play.fill", .red)
        case .appearance: return ("paintpalette.fill", .indigo)
        case .sections: return ("square.grid.2x2.fill", .blue)
        case .general: return ("gearshape.fill", .gray)
        case .storage: return ("internaldrive.fill", .orange)
        case .about: return ("info.circle.fill", .gray)
        }
    }

    // 搜索只读取索引，具体控件在进入分类后创建。
    var entries: [(title: String, aliases: String)] {
        switch self {
        case .accounts: return [
            ("当前账号", "个人简介"),
            ("添加账号", "切换账号 退出登录 重新登录"),
            ("导出登录数据", "剪贴板"),
            ("导入登录数据", "剪贴板"),
            ("导出配置备份", "剪贴板 配置 备份 本地歌单"),
            ("导入配置备份", "剪贴板 配置 备份 本地歌单"),
            ("导出配置文件", "配置 备份 设置"),
            ("导入配置文件", "配置 恢复 设置")
        ]
        case .playback: return [
            ("播放来源", "音源模式 路径优先 官方"),
            ("Wi-Fi 音质", "无损 Hi-Res wifi"),
            ("移动数据音质", "蜂窝"),
            ("下载音质", ""),
            ("本地优先", "下载 离线文件 播放音质"),
            ("自动续播", "主动暂停时不续播"),
            ("允许与其他应用同时播放", "共同播放 混音播放"),
            ("提前预加载", "预加载 缓存 队列"),
            ("仅 Wi-Fi", "移动数据 流量 预加载 Wi-Fi"),
            ("音效", "均衡器 EQ"),
            ("睡眠定时", "定时关闭"),
            ("自动混音", "智能衔接 淡入淡出 mix"),
            ("无源跳歌等待", "无音源 跳歌 解析超时 看门狗")
        ]
        case .sources: return [
            ("自定义音源", "脚本 导入")
        ]
        case .player: return [
            ("动态封面", "播放器页面"),
            ("Apple Music播放器", "AppleMusic 播放器风格 播放器页面"),
            ("横屏自动全屏播放", "横屏 全屏 播放器页面 自动"),
            ("副歌定位", "副歌 高潮 定位点 区域 进度条 播放器页面"),
            ("底部常用功能管理", "底部按钮 液态按钮 扁平化 播放器页面"),
            ("播放控制条进度条美化", "播放控制器进度条美化 播放控制器进度 迷你播放器进度 进度填充 填充强度 播放控制条"),
            ("歌词进度填充", "填充强度 歌词胶囊 底栏歌词 播放控制条"),
            ("播放控制条切歌按钮", "播放控制器切歌按钮 控制器切歌按钮 切歌按钮 上一首 下一首 播放控制条"),
            ("播放控制条歌词", "迷你播放器歌词 控制条歌词 播放控制条"),
            ("系统锁屏全屏封面", "锁屏全屏封面 锁屏封面 系统播放器"),
            ("系统播放器歌词", "锁屏歌词 控制中心歌词 系统播放器"),
            ("竖屏歌单封面风格", "经典 渐变"),
            ("横屏歌单封面风格", "Cover Flow 流光")
        ]
        case .appearance: return [
            ("主题", "浅色 深色 跟随系统"),
            ("主页风格", "列表主页 大图主页 我的页风格"),
            ("全局玻璃以及壁纸", "液态玻璃 我的页玻璃"),
            ("壁纸", "壁纸库 浅色壁纸 深色壁纸 自定义壁纸 图片 横屏壁纸 竖屏壁纸 壁纸用于其他板块页"),
            ("自建玻璃", "Anyu 磨砂强度 透明度"),
            ("平台主题色", ""),
            ("自定义主题色", "颜色 色板 主题色"),
            ("主界面环境色", "背景色强度"),
            ("全局字体大小", "缩放")
        ]
        case .sections: return [
            ("底栏风格", "板块管理 底栏管理 底栏和播放控制条 双播放器底栏 竖式底栏 实体底栏 实体材质底栏 非悬浮底栏 Safari底栏 歌词底栏 仅板块底栏"),
            ("播放控制条进度条美化", "播放控制器进度条美化 播放控制器进度 迷你播放器进度 进度填充 播放控制条 底栏和播放控制条"),
            ("播放控制条切歌按钮", "播放控制器切歌按钮 控制器切歌按钮 切歌按钮 上一首 下一首 播放控制条 底栏和播放控制条"),
            ("播放控制条歌词", "迷你播放器歌词 控制条歌词 播放控制条 底栏和播放控制条"),
            ("底栏图标粗细", ""),
            ("底栏文字", ""),
            ("底栏歌词对齐", ""),
            ("推荐页板块", "分组方式 横屏分组 QQ音乐 网易云 酷狗 汽水 波点"),
            ("我的音乐板块", "最近播放 每日推荐 我的收藏 我的下载 音乐云盘 听歌排行"),
            ("主页歌单展示", "创建的歌单 收藏的歌单 我喜欢的音乐 其他已登录账号"),
            ("右上角功能管理", "切换账号 搜索按钮 私信")
        ]
        case .general: return [
            ("语言", "简体中文 英语 跟随系统 Language English Chinese"),
            ("触控反馈", "振动"),
            ("音乐触感（实验性功能）", "音乐触感 震动 触感 节奏 实验性功能"),
            ("强制 120 帧", "高刷 120Hz 帧率 流畅"),
            ("冷启动板块", "启动页"),
            ("听歌时长上报", "网易云 QQ 汽水 酷狗 官方 时长 同步 打卡"),
            ("点击搜索自动弹出键盘", "搜索 键盘 自动聚焦"),
            ("播放时播放器页面屏幕常亮", "常亮 息屏 锁屏"),
            ("CarPlay", "车载 车机"),
            ("iCloud 同步", "数据同步 登录同步")
        ]
        case .storage: return [
            ("缓存管理", "清除缓存"),
            ("已下载", "")
        ]
        case .about: return [
            ("关于 Antunes", "版本 更新 开源许可")
        ]
        }
    }
    #endif
}

#if os(iOS)
private struct SettingsHome: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qq = QQMusicAuth.shared
    @ObservedObject private var extra = ExtraPlatformAuthStore.shared
    @SceneStorage("settings.home.query") private var query = ""
    @State private var searchFocused = false

    private var identity: (name: String, platform: String, avatar: URL?) {
        if extra.isLoggedIn, let platform = extra.activePlatform {
            return (extra.nickname.isEmpty ? String(localized: "当前账号", bundle: AppLanguage.bundle) : extra.nickname, platform.displayName, URL(string: extra.avatarURL))
        }
        if let profile = account.profile {
            return (profile.nickname, String(localized: "网易云音乐", bundle: AppLanguage.bundle), profile.avatarUrl?.resizedImageURL(96))
        }
        if qq.isLoggedIn {
            return (qq.nickname.isEmpty ? String(localized: "当前账号", bundle: AppLanguage.bundle) : qq.nickname, String(localized: "QQ 音乐", bundle: AppLanguage.bundle), URL(string: qq.avatarURL))
        }
        return (String(localized: "登录或添加账号", bundle: AppLanguage.bundle), String(localized: "账号管理", bundle: AppLanguage.bundle), nil)
    }

    private func link(_ category: SettingsCategory, target: String? = nil) -> some View {
        let page: SettingsView.SettingsPage
        switch category {
        case .storage: page = .storage
        case .about: page = .about
        default: page = .category(category, target)
        }
        return NavigationLink(value: page) {
            HStack(spacing: 12) {
                Image(systemName: category.icon.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 29, height: 29)
                    .background(category.icon.color, in: RoundedRectangle(cornerRadius: 7))
                Text(L(target ?? category.rawValue))
                Spacer()
                if target != nil {
                    Text(L(category.rawValue)).font(.caption).foregroundStyle(.secondary)
                } else if category == .about {
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var results: [SettingsCategory: [String]] {
        let term = query.filter { !$0.isWhitespace }.lowercased()
        var matches: [SettingsCategory: [String]] = [:]
        for category in SettingsCategory.allCases {
            let rows = category.entries.filter {
                ($0.title + $0.aliases + L($0.title)).filter { !$0.isWhitespace }.lowercased().contains(term)
            }.map { $0.title }
            if !rows.isEmpty { matches[category] = rows }
            else if (category.rawValue + L(category.rawValue)).filter({ !$0.isWhitespace }).lowercased().contains(term) {
                matches[category] = [category.rawValue]
            }
        }
        return matches
    }

    var body: some View {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        Form {
            if searching {
                let found = results
                if found.isEmpty { Text("未找到匹配设置").foregroundStyle(.secondary) }
                ForEach(SettingsCategory.allCases, id: \.self) { category in
                    ForEach(found[category] ?? [], id: \.self) { title in
                        link(category, target: title)
                    }
                }
            } else {
                Section {
                    NavigationLink(value: SettingsView.SettingsPage.category(.accounts, nil)) {
                        let user = identity
                        HStack(spacing: 12) {
                            Group {
                                if let url = user.avatar {
                                    CachedAsyncImage(url: url, animated: false)
                                } else {
                                    Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 46, height: 46).clipShape(Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text(user.name).font(.headline).lineLimit(1)
                                Text(user.platform).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 4)
                    }
                }
                Section {
                    link(.playback)
                    link(.sources)
                }
                Section {
                    link(.appearance)
                    link(.sections)
                    link(.player)
                }
                Section {
                    link(.general)
                    link(.storage)
                    link(.about).accessibilityIdentifier("settingsAboutButton")
                }
            }
        }
        .formStyle(.grouped)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 只给列表末项留出滚动空间，搜索框外仍能看见下方内容。
            Color.clear.frame(height: 60).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 6) {
                PlaylistSearchField(text: $query, isFocused: $searchFocused,
                                    placeholder: "搜索设置", hint: "按名称搜索设置项",
                                    identifier: "settingsSearch")
                if searchFocused {
                    Button {
                        searchFocused = false
                        query = ""
                    } label: {
                        Text("取消")
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 16)
                            .frame(height: 44)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .nativeGlassCapsule()
                }
            }
            .frame(height: 52)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .onDisappear { searchFocused = false }
        .background {
            SettingsScrollPosition(key: searching ? "settings.results.scrollY" : "settings.home.scrollY")
                .id(searching)
        }
    }
}
#endif

struct SettingsView: View {
    @State private var searchText = ""
    @SceneStorage("settings.expandedGroups") private var savedGroups = ""
    private var expandedGroups: Set<String> {
        get { Set(savedGroups.split(separator: ",").map(String.init)) }
        nonmutating set { savedGroups = newValue.sorted().joined(separator: ",") }
    }
    #if os(iOS)
    @AppStorage("carPlayEnabled") private var carPlayEnabled = false
    @ObservedObject private var carPlayAccess = CarPlayAccess.shared
    fileprivate let category: SettingsCategory
    private let searchTarget: String?
    @State private var located = false

    fileprivate init(category: SettingsCategory, searchTarget: String?) {
        self.category = category
        self.searchTarget = searchTarget
    }
    #endif
    @State private var playbackSourcesInfoPresented = false
    @ObservedObject private var playbackSources = PlaybackSources.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    private var playbackSourceMode: Binding<String> {
        Binding(
            get: { playbackSources.mode.rawValue },
            set: { newValue in
                let next = PlaybackSources.Mode(stored: newValue)
                guard playbackSources.mode != next else { return }
                playbackSources.setMode(next)
                PlayerService.shared.reloadCurrentTrackForSourceChange()
            }
        )
    }

    #if os(iOS)
    var coverPreference = CollectionCoverPreference()
    #endif
    @State private var configExportDocument: AntunesConfigDocument?
    @State private var isExportingConfig = false
    @State private var isImportingConfig = false
    @AppStorage("tabBarShowsLabels") private var showsTabBarLabels = false
    @AppStorage("showQuickAccount") private var showQuickAccount = true
    @AppStorage("showQuickSearch") private var showQuickSearch = true
    @AppStorage("showQuickMessages") private var showQuickMessages = true
    @AppStorage("bottomBarIconWeight") private var bottomBarIconWeight = "thin"
    @AppStorage("touchFeedback") private var touchFeedback = false
    @AppStorage("bottomBarLyrics") private var bottomBarLyrics = true
    @AppStorage("safariTabBar") private var safariTabBar = false
    @AppStorage("verticalTabBar") private var verticalTabBar = false
    @AppStorage("solidTabBar") private var solidTabBar = false

    #if os(iOS)
    @AppStorage("dualPlayerBar") private var dualPlayerBar = false
    private enum BottomBarStyle: Hashable { case sections, lyrics, safari, vertical, dual, solid }

    // Keep existing per-account choices and use the original keys for older clients.
    private var bottomBarStyle: Binding<BottomBarStyle> {
        Binding(get: {
            if dualPlayerBar { return .dual }
            if verticalTabBar { return .vertical }
            if solidTabBar { return .solid }
            if #available(iOS 26.0, *), safariTabBar { return .safari }
            return bottomBarLyrics ? .lyrics : .sections
        }, set: { style in
            dualPlayerBar = style == .dual
            DualPlayback.shared.configure(dualPlayerBar)
            if style == .dual { return }
            if style == .sections || style == .lyrics { bottomBarLyrics = style == .lyrics }
            verticalTabBar = style == .vertical
            solidTabBar = style == .solid
            safariTabBar = style == .safari
        })
    }
    #endif
    #if os(iOS)
    @AppStorage("customGlass") private var customGlass = false
    #endif
    @AppStorage("libraryGlass") private var libraryGlassOn = false
    @AppStorage("libraryLayoutStyle") private var libraryLayoutStyle = "list"
    @AppStorage("lyricBarAlignment") private var lyricBarAlignment = "center"
    @AppStorage("tabOrder") private var tabOrder = "home,explore,fm,search,library"
    @AppStorage("startTab") private var startTab = "library"
    @AppStorage("libraryOrder") private var libraryOrder = "liked,localPlaylists,daily,recents,collections,downloads,cloud,rank"
    @AppStorage(HomeFeedBlock.blocksKey) private var homeFeedBlocks = ""
    @AppStorage(HomeFeedGrouping.storageKey) private var storedHomeFeedGrouping = ""
    @AppStorage(HomeFeedBlock.orderKey) private var homeFeedOrder = HomeFeedBlock.defaultOrder
    @AppStorage("libraryShowsCreatedPlaylists") private var libraryShowsCreatedPlaylists = true
    @AppStorage("libraryShowsCollectedPlaylists") private var libraryShowsCollectedPlaylists = true
    @AppStorage("libraryShowsOtherAccountsPlaylists") private var libraryShowsOtherAccountsPlaylists = false
    @AppStorage("libraryHiddenOtherAccountScopes") private var libraryHiddenOtherAccountScopes = ""

    private struct OtherAccountEntry: Identifiable {
        let platform: MusicPlatform
        let accountID: String
        let accountLabel: String
        var key: String { OtherAccountPlaylistsModel.scopeKey(platform: platform, accountID: accountID) }
        var id: String { key }
    }

    /// 「展示其他已登录账号的歌单」下的逐账号开关列表。
    /// 当前正在使用的账号键：只排除它本人，同平台的其他账号仍然可单独开关。
    private var activeAccountKey: String? {
        let platform = account.activePlatform
        let accountID: String?
        switch platform {
        case .netease: accountID = account.authenticatedAccountID.map(String.init)
        case .qq: accountID = QQMusicAuth.shared.isLoggedIn ? QQMusicAuth.shared.uin : nil
        case .kugou, .qishui, .bodian, .spotify, .appleMusic: accountID = ExtraPlatformAuthStore.shared.activeAccountID
        }
        return OtherAccountPlaylistsModel.activeAccountKey(platform: platform, accountID: accountID)
    }

    private var otherAccountsForPlaylists: [OtherAccountEntry] {
        PlaybackSources.shared.savedAccounts().compactMap { saved in
            let platform = saved.platform.platform
            guard !saved.id.isEmpty, saved.key != activeAccountKey else { return nil }
            return OtherAccountEntry(platform: platform,
                                     accountID: saved.id,
                                     accountLabel: Self.nickname(platform: platform, accountID: saved.id) ?? saved.id)
        }
        .sorted { $0.key < $1.key }
    }

    /// 账号显示名：从各平台已保存列表里取昵称，取不到就用 id。
    private static func nickname(platform: MusicPlatform, accountID: String) -> String? {
        switch platform {
        case .netease:
            guard let uid = Int(accountID) else { return nil }
            let name = AccountStore.shared.savedAccounts.first { $0.id == uid }?.nickname ?? ""
            return name.isEmpty ? nil : name
        case .qq:
            let name = QQMusicAuth.shared.savedAccounts.first { $0.id == accountID }?.nickname ?? ""
            return name.isEmpty ? nil : name
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            let name = ExtraPlatformAuthStore.shared.savedAccounts
                .first { $0.platform == platform && $0.userID == accountID }?.nickname ?? ""
            return name.isEmpty ? nil : name
        }
    }

    private func otherAccountToggle(_ entry: OtherAccountEntry) -> Binding<Bool> {
        Binding(
            get: {
                !OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes).contains(entry.key)
            },
            set: { isOn in
                var hidden = OtherAccountPlaylistsModel.hiddenScopes(from: libraryHiddenOtherAccountScopes)
                if isOn { hidden.remove(entry.key) } else { hidden.insert(entry.key) }
                libraryHiddenOtherAccountScopes = hidden.sorted().joined(separator: ",")
            }
        )
    }
    @AppStorage("libraryShowsLiked") private var libraryShowsLiked = true
    @AppStorage("libraryShowsLocalPlaylists") private var libraryShowsLocalPlaylists = true
    @AppStorage("libraryShowsDaily") private var libraryShowsDaily = true
    @AppStorage("libraryShowsRecents") private var libraryShowsRecents = true
    @AppStorage("libraryShowsRank") private var libraryShowsRank = true
    @AppStorage("libraryShowsCollections") private var libraryShowsCollections = true
    @AppStorage("libraryShowsDownloads") private var libraryShowsDownloads = true
    @AppStorage("libraryShowsCloud") private var libraryShowsCloud = true
    @StateObject private var customSourcesPresentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var qqAuth = QQMusicAuth.shared
    @ObservedObject private var extraAuth = ExtraPlatformAuthStore.shared
    @Environment(\.openDestination) private var openDestination
    #if os(macOS)
    @AppStorage(SettingsManager.Keys.menuBarPlayer) private var showMenuBarPlayer = false
    @State private var navigationPath: [SettingsPage] = []
    #else
    @State private var editingProfileBioFor: String?
    @State private var profileBioDraft = ""

    private func profileBioPlatform(for key: String) -> MusicPlatform {
        MusicPlatform.allCases.first { key.hasPrefix("\($0.scopePrefix):") } ?? .netease
    }
    #endif
    @State private var showAddAccount = false
    @State private var switchingAccount: String?
    @State private var configBackupPreview: ConfigBackupService.Summary?
    @State private var configBackupText = ""
    private let toasts = ToastCenter.shared

    fileprivate enum SettingsPage: Hashable, Codable {
        case storage
        case about
        #if os(iOS)
        case soundEffects
        case autoMix
        case bottomActions
        case category(SettingsCategory, String?)
        #endif
        #if os(macOS)
        case shortcuts
        #endif
    }

    var body: some View {
        #if os(macOS)
        NavigationStack(path: $navigationPath) { settingsForm }
            .toolbar {
                if !navigationPath.isEmpty {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            _ = navigationPath.popLast()
                        } label: {
                            Label("返回", systemImage: "chevron.backward")
                        }
                        .labelStyle(.iconOnly)
                    }
                }
            }
            .background(SettingsWindowToolbar(onClose: { navigationPath.removeAll() }))
            .frame(width: 520, height: 620)
            .overlay(alignment: .top) { SettingsToastOverlay() }
            .filePickerHost(fileImporter)
            .modifier(CustomSourcesPresenter(presentation: customSourcesPresentation))
            .sheet(isPresented: $playbackSourcesInfoPresented) {
                PlaybackSourcesInfoSheet(currentMode: playbackSources.mode)
            }
        #else
        // Navigation lives in `SettingsSheet`, which observes no settings.
        ScrollViewReader { proxy in
            Group {
                if category == .appearance {
                    settingsForm.modifier(WallpaperPresenter())
                } else {
                    settingsForm
                }
            }.task {
                guard !located, let searchTarget else { return }
                if category == .sections {
                    let groups = ["底栏风格": "homeTabs",
                                  "底栏歌词对齐": "homeTabs",
                                  "推荐页板块": "recommendedSections", "我的音乐板块": "libraryRows",
                                  "主页歌单展示": "libraryPlaylists", "右上角功能管理": "quickActions"]
                    if let group = groups[searchTarget] { expandedGroups.insert(group) }
                }
                await Task.yield()
                guard !Task.isCancelled else { return }
                let target = searchTarget == "壁纸" && !libraryGlassOn ? "全局玻璃以及壁纸" : searchTarget
                proxy.scrollTo(target, anchor: .center)
                located = true
            }
        }
            .filePickerHost(fileImporter)
            .modifier(CustomSourcesPresenter(presentation: customSourcesPresentation))
            .sheet(isPresented: $playbackSourcesInfoPresented) {
                PlaybackSourcesInfoSheet(currentMode: playbackSources.mode)
            }
        #endif
    }

    private var trimmedSearchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchingSettings: Bool { !trimmedSearchQuery.isEmpty }

    private func matchesSearch(_ keywords: String...) -> Bool {
        let query = trimmedSearchQuery
        guard !query.isEmpty else { return true }
        return keywords.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func groupExpanded(_ id: String) -> Binding<Bool> {
        Binding(
            get: { isSearchingSettings || expandedGroups.contains(id) },
            set: { isOpen in
                if isOpen { expandedGroups.insert(id) } else { expandedGroups.remove(id) }
            }
        )
    }

    private var matchesPlaybackSourceRow: Bool { matchesSearch("播放来源", "音源模式", "账号切换", "自动", "自定义") }
    private var matchesQualityRows: Bool { matchesSearch("音质", "Wi-Fi 音质", "移动数据音质", "下载音质", "无损", "Hi-Res") }
    private var matchesSoundEffectsRow: Bool { matchesSearch("音效", "均衡器", "EQ") }
    private var matchesSleepTimerRow: Bool { matchesSearch("睡眠定时", "定时关闭") }
    private var matchesAutoMixRow: Bool { matchesSearch("自动混音", "淡入淡出", "mix") }
    private var matchesResolveWatchdogRow: Bool { matchesSearch("无源跳歌等待", "无音源", "跳歌", "解析超时", "看门狗") }
    private var matchesConcurrentPlaybackRow: Bool { matchesSearch("允许与其他应用同时播放", "混音播放") }
    private var matchesAutoResumeRow: Bool { matchesSearch("自动续播", "主动暂停时不续播", "续播") }
    private var matchesPreferLocalRow: Bool { matchesSearch("本地优先", "下载", "离线文件", "播放音质") }
    private var matchesPreloadRows: Bool { matchesSearch("提前预加载", "预加载", "仅 Wi-Fi", "移动数据", "流量") }
    private var matchesPlaybackSection: Bool {
        matchesSearch("播放与音效", "播放") || matchesPlaybackSourceRow || matchesQualityRows
            || matchesPreferLocalRow || matchesPreloadRows || matchesSoundEffectsRow || matchesSleepTimerRow || matchesAutoMixRow || matchesResolveWatchdogRow || matchesAutoResumeRow || matchesConcurrentPlaybackRow
    }

    private var matchesCustomSourcesSection: Bool { matchesSearch("自定义音源", "音源", "脚本", "导入") }
    private var matchesHomeTabsGroup: Bool { matchesSearch("底栏管理", "底栏风格", "双播放器底栏", "仅板块底栏", "歌词底栏", "竖式底栏", "非悬浮底栏", "实体材质底栏", "实体底栏", "长按切换账号", "底栏歌词", "Safari底栏", "Safari", "原生底栏", "主页板块", "推荐", "精选", "探索", "漫游", "搜索", "我的", "底栏", "板块管理") }
    private var matchesLibraryRowsGroup: Bool { matchesSearch("我的音乐板块", "我喜欢的音乐", "每日推荐", "最近播放", "我的收藏", "我的下载", "音乐云盘", "听歌排行", "板块管理") }
    private var matchesLibraryPlaylistsGroup: Bool { matchesSearch("主页歌单展示", "展示创建的歌单", "展示收藏的歌单", "我喜欢的音乐显示在创建的歌单", "展示其他已登录账号的歌单", "板块管理") }
    private var matchesRecommendedSectionsGroup: Bool { matchesSearch("推荐页板块", "推荐板块", "分组方式", "全屏分组", "不分组", "横屏分组", "网易云", "QQ音乐", "酷狗", "汽水", "波点", "板块管理") }
    private var matchesQuickActions: Bool { matchesSearch("板块管理", "右上角功能管理", "切换账号", "搜索按钮", "私信") }
    private var matchesSectionManagement: Bool {
        matchesSearch("板块管理") || matchesQuickActions || matchesHomeTabsGroup || matchesLibraryRowsGroup
            || matchesLibraryPlaylistsGroup || matchesRecommendedSectionsGroup
    }

    private var matchesPortraitCoverRow: Bool { matchesSearch("竖屏歌单封面风格", "经典歌单封面", "渐变封面柔和", "渐变封面压暗", "外观") }
    private var matchesLandscapeCoverRow: Bool { matchesSearch("横屏歌单封面风格", "Cover Flow", "渐变封面流光", "外观") }
    private var matchesMotionCoverRow: Bool { matchesSearch("动态封面", "Apple Music 网页", "播放器页面") }
    private var matchesMiniPlayerProgressRow: Bool { matchesSearch("播放控制条进度条美化", "播放控制器进度条美化", "播放控制器进度", "迷你播放器进度", "进度填充", "填充强度", "播放条进度", "播放控制条", "播放器") }
    private var matchesLyricProgressFillRow: Bool { matchesSearch("歌词进度填充", "填充强度", "歌词胶囊", "播放进度", "进度填充", "播放控制条", "播放器") }
    private var matchesMiniPlayerTrackButtonsRow: Bool { matchesSearch("播放控制条切歌按钮", "播放控制器切歌按钮", "控制器切歌按钮", "切歌按钮", "上一首", "下一首", "播放控制条", "播放器") }
    private var matchesMiniPlayerLyricsRow: Bool { matchesSearch("播放控制条歌词", "迷你播放器歌词", "控制条歌词", "歌词", "播放控制条", "播放器") }
    private var matchesLockScreenArtworkRow: Bool { matchesSearch("系统锁屏全屏封面", "锁屏全屏封面", "锁屏", "全屏静态封面", "锁屏封面", "系统播放器") }
    private var matchesSystemPlayerLyricsRow: Bool {
        #if os(iOS)
        matchesSearch("系统播放器歌词", "锁屏歌词", "控制中心歌词", "锁屏", "系统播放器", "播放器")
        #else
        false
        #endif
    }
    private var matchesAppleMusicPlayerRow: Bool { matchesSearch("Apple Music播放器", "AppleMusic", "Apple Music") }
    private var matchesLandscapeAutoRow: Bool { matchesSearch("横屏自动全屏播放", "横屏", "全屏播放") }
    private var matchesChorusPositioningRow: Bool { matchesSearch("副歌定位", "副歌", "高潮", "定位点", "区域", "进度条") }
    private var matchesBottomActionsRow: Bool { matchesSearch("底部常用功能管理", "底部常用功能", "底部按钮", "底部", "默认播放器", "原生布局", "液态按钮", "扁平化") }
    #if os(iOS)
    private var carPlaySetting: some View {
        let available = carPlayAccess.state == .available
        let preference = Binding(
            get: { available && carPlayEnabled },
            set: { enabled in
                guard available else { return }
                carPlayEnabled = enabled
                CarPlayConnector.shared.applyPreference(enabled)
            }
        )
        return Toggle(isOn: preference) {
            VStack(alignment: .leading, spacing: 2) {
                Text("CarPlay")
                Group {
                    switch carPlayAccess.state {
                    case .available:
                        Text("在车载屏幕上浏览歌单并控制播放。")
                    case .unauthorized:
                        Text("当前签名没有 CarPlay 音频权限，手机播放不受影响。")
                    case .missingScene:
                        Text("当前安装包缺少 CarPlay 车载组件。")
                    case .unknown:
                        Text("暂时无法确认 CarPlay 权限，连接车机后将自动检测。")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(!available)
        .accessibilityIdentifier("carPlayEnabled")
    }
    #endif

    private var matchesPlayerSection: Bool {
        matchesSearch("播放器") || matchesMotionCoverRow || matchesLyricProgressFillRow || matchesMiniPlayerProgressRow || matchesMiniPlayerTrackButtonsRow || matchesMiniPlayerLyricsRow || matchesLockScreenArtworkRow || matchesSystemPlayerLyricsRow || matchesAppleMusicPlayerRow || matchesLandscapeAutoRow || matchesChorusPositioningRow || matchesBottomActionsRow
    }
    private var matchesCustomGlassRow: Bool {
        #if os(iOS)
        matchesSearch("自建玻璃", "Anyu", "磨砂强度", "透明度", "玻璃", "外观")
        #else
        false
        #endif
    }
    private var matchesLibraryGlassRow: Bool { matchesSearch("全局玻璃以及壁纸", "我的页玻璃", "“我的”页玻璃", "液态玻璃", "磨砂", "外观") }
    private var matchesWallpaperRow: Bool { matchesSearch("壁纸", "“我的”页壁纸", "竖屏壁纸", "横屏壁纸", "壁纸用于其他板块页", "外观") }
    private var matchesAmbientRow: Bool { matchesSearch("平台主题色", "自定义主题色", "主题色", "颜色", "主界面环境色", "背景色强度", "环境色", "外观") }
    private var matchesBottomBarLyricsRow: Bool { matchesSearch("底栏歌词", "底栏歌词对齐", "歌词进度填充", "填充强度", "播放进度", "外观") }
    private var matchesTabBarLabelsRow: Bool { matchesSearch("底栏文字", "外观") }
    private var matchesStartTabRow: Bool { matchesSearch("冷启动板块", "启动页", "外观") }
    private var matchesAppearanceThemeRow: Bool { matchesSearch("主题", "浅色", "深色", "跟随系统", "外观") }
    private var matchesAnnotationRow: Bool { matchesSearch("日文歌词读音", "罗马音", "假名", "外观") }
    private var matchesFontScaleRow: Bool { matchesSearch("全局字体大小", "字体大小", "缩放", "外观") }
    private var matchesMacAppearanceRows: Bool { matchesSearch("点击封面打开专辑", "显示歌词翻译", "逐字歌词", "卡拉OK", "桌面歌词", "外观") }
    private var matchesAppearanceSection: Bool {
        matchesPortraitCoverRow || matchesLandscapeCoverRow
            || matchesLibraryGlassRow || matchesCustomGlassRow || matchesWallpaperRow || matchesAmbientRow || matchesBottomBarLyricsRow
            || matchesTabBarLabelsRow || matchesStartTabRow || matchesAppearanceThemeRow
            || matchesAnnotationRow || matchesFontScaleRow || matchesMacAppearanceRows
    }

    private var matchesStorageSection: Bool { matchesSearch("存储", "存储空间", "缓存", "已下载") }
    private var matchesGeneralSection: Bool { matchesSearch("通用", "在菜单栏显示", "快捷键") }
    private var matchesSyncSection: Bool { matchesSearch("同步", "iCloud", "WebDAV", "局域网", "云同步") }
    private var matchesAccountSection: Bool { matchesSearch("账号", "当前账号", "添加账号", "切换账号", "退出登录", "导入登录数据", "导出登录数据", "导出配置备份", "导入配置备份", "剪贴板", "个人简介", "配置", "导出配置文件", "导入配置文件") }
    private var matchesAboutSection: Bool { matchesSearch("关于", "Antunes", "版本") }

    private var hasAnyMatchingSection: Bool {
        #if os(macOS)
        let generalMatch = matchesGeneralSection
        #else
        let generalMatch = false
        #endif
        return matchesPlaybackSection || matchesCustomSourcesSection || matchesSectionManagement || matchesPlayerSection
            || matchesAppearanceSection || matchesSearch("触控", "触控反馈", "振动") || matchesStorageSection || generalMatch
            || matchesSyncSection || matchesAccountSection || matchesAboutSection
    }

    // MARK: - 主页板块排序

    private func orderedKeys(_ all: [String], stored: String) -> [String] {
        let order = stored.split(separator: ",").map(String.init)
        return all.sorted { a, b in
            (order.firstIndex(of: a) ?? 99) < (order.firstIndex(of: b) ?? 99)
        }
    }

    private var orderedTabs: [String] {
        orderedKeys(["home", "explore", "fm", "search", "library"], stored: tabOrder)
    }

    private var orderedLibraryRows: [String] {
        let all: [String]
        switch account.activePlatform {
        case .netease, .kugou:
            all = ["liked", "localPlaylists", "daily", "recents", "collections", "downloads", "cloud", "rank"]
        case .qq:
            all = ["liked", "localPlaylists", "daily", "recents", "collections", "downloads", "rank"]
        case .bodian, .spotify, .appleMusic:
            all = ["liked", "localPlaylists", "daily", "recents", "collections", "downloads", "rank"]
        case .qishui:
            all = ["liked", "localPlaylists", "recents", "collections", "downloads", "rank"]
        }
        return orderedKeys(all, stored: libraryOrder)
    }

    private func libraryRowTitle(_ key: String) -> String {
        switch key {
        case "liked": return String(localized: "我喜欢的音乐", bundle: AppLanguage.bundle)
        case "localPlaylists": return String(localized: "本地聚合", bundle: AppLanguage.bundle)
        case "daily": return String(localized: "每日推荐", bundle: AppLanguage.bundle)
        case "recents": return String(localized: "最近播放", bundle: AppLanguage.bundle)
        case "rank": return String(localized: "听歌排行", bundle: AppLanguage.bundle)
        case "collections": return String(localized: "我的收藏", bundle: AppLanguage.bundle)
        case "downloads": return String(localized: "我的下载", bundle: AppLanguage.bundle)
        case "cloud": return String(localized: "音乐云盘", bundle: AppLanguage.bundle)
        default: return key
        }
    }

    private func libraryRowBinding(for key: String) -> Binding<Bool> {
        switch key {
        case "liked": return $libraryShowsLiked
        case "localPlaylists": return $libraryShowsLocalPlaylists
        case "daily": return $libraryShowsDaily
        case "recents": return $libraryShowsRecents
        case "rank": return $libraryShowsRank
        case "collections": return $libraryShowsCollections
        case "downloads": return $libraryShowsDownloads
        case "cloud": return $libraryShowsCloud
        default: return .constant(true)
        }
    }

    #if os(iOS)
    @ViewBuilder private var collectionCoverOptions: some View {
        Text("经典歌单封面").tag("classic")
        Text("渐变封面柔和").tag("gradient")
        Text("渐变封面压暗").tag("gradientDimmed")
    }
    #endif

    private func tabTitle(_ key: String) -> String {
        switch key {
        case "home": return String(localized: "推荐", bundle: AppLanguage.bundle)
        case "explore": return account.activePlatform.isExtraPlatform ? String(localized: "探索", bundle: AppLanguage.bundle) : String(localized: "精选", bundle: AppLanguage.bundle)
        case "fm": return String(localized: "漫游", bundle: AppLanguage.bundle)
        case "library": return String(localized: "我的", bundle: AppLanguage.bundle)
        case "search": return String(localized: "搜索", bundle: AppLanguage.bundle)
        default: return key
        }
    }

    private func binding(for key: String) -> Binding<Bool> {
        switch key {
        case "home": return $settings.showHome
        case "explore": return $settings.showExplore
        case "fm": return $settings.showFM
        case "library": return $settings.showLibrary
        case "search": return $settings.showSearch
        default: return .constant(true)
        }
    }

    /// 一组可排序行：当前顺序，以及顺序的回写方式。
    private struct ReorderStore {
        var order: [String]
        var commit: ([String]) -> Void
    }

    /// 三个点菜单里的四种移动。
    private enum RowMove: String, CaseIterable {
        case top = "移到顶部"
        case up = "上移"
        case down = "下移"
        case bottom = "移到底部"

        var symbol: String {
            switch self {
            case .top: return "arrow.up.to.line"
            case .up: return "arrow.up"
            case .down: return "arrow.down"
            case .bottom: return "arrow.down.to.line"
            }
        }
    }

    private var tabStore: ReorderStore {
        ReorderStore(order: orderedTabs) { keys in
            tabOrder = keys.joined(separator: ",")
        }
    }

    private var libraryStore: ReorderStore {
        ReorderStore(order: orderedLibraryRows) { keys in
            libraryOrder = keys.joined(separator: ",")
        }
    }

    /// 只把 `key` 挪一格或挪到端点，其余行保持相对顺序。
    private func moveRow(_ key: String, _ move: RowMove, store: ReorderStore) {
        var order = store.order
        guard order.count > 1, let index = order.firstIndex(of: key) else { return }
        switch move {
        case .top:
            guard index > 0 else { return }
            order.remove(at: index)
            order.insert(key, at: 0)
        case .up:
            guard index > 0 else { return }
            order.swapAt(index, index - 1)
        case .down:
            guard index < order.count - 1 else { return }
            order.swapAt(index, index + 1)
        case .bottom:
            guard index < order.count - 1 else { return }
            order.remove(at: index)
            order.append(key)
        }
        withAnimation(AppAnimation.standard) { store.commit(order) }
    }

    private func canMove(_ key: String, _ move: RowMove, store: ReorderStore) -> Bool {
        guard let index = store.order.firstIndex(of: key) else { return false }
        switch move {
        case .top, .up: return index > 0
        case .down, .bottom: return index < store.order.count - 1
        }
    }

    private var feedStore: ReorderStore {
        ReorderStore(order: orderedHomeFeedBlocks) { keys in
            homeFeedOrder = keys.joined(separator: ",")
        }
    }

    private var orderedHomeFeedBlocks: [String] {
        HomeFeedBlock.order(homeFeedOrder).map(\.rawValue)
    }

    /// 与推荐页同一套自愈规则：至少保留一个平台，缺省是「我的音乐 + 当前主平台」。
    private var enabledHomeFeedBlocks: Set<HomeFeedBlock> {
        HomeFeedBlock.sanitized(homeFeedBlocks, active: account.activePlatform)
    }

    private func homeFeedBinding(for block: HomeFeedBlock) -> Binding<Bool> {
        Binding(
            get: { enabledHomeFeedBlocks.contains(block) },
            set: { isOn in
                var set = enabledHomeFeedBlocks
                if isOn {
                    set.insert(block)
                } else {
                    set.remove(block)
                }
                // 关掉最后一个平台板块会让推荐页彻底没有平台内容，直接拒绝并保持原状。
                if set.intersection(HomeFeedBlock.platformBlocks).isEmpty {
                    let current = HomeFeedBlock.block(for: account.activePlatform) ?? .netease
                    set.insert(current)
                }
                homeFeedBlocks = HomeFeedBlock.serialized(set, order: HomeFeedBlock.order(homeFeedOrder))
            }
        )
    }

    /// 「我的音乐」可以随意开关；平台板块在只剩它一个时强制开启（开关变灰，不可关闭）。
    private func homeFeedRow(_ block: HomeFeedBlock) -> some View {
        let forced = HomeFeedBlock.isLastEnabledPlatform(block, in: enabledHomeFeedBlocks)
        return reorderRow(block.rawValue, title: block.title,
                          isOn: homeFeedBinding(for: block), store: { feedStore })
            .disabled(forced)
            .opacity(forced ? 0.45 : 1)
    }

    private var orderedPlatformFeedRows: [HomeFeedBlock] {
        HomeFeedBlock.order(homeFeedOrder)
    }

    @ViewBuilder
    private var recommendedSectionsSection: some View {
        DisclosureGroup("推荐页板块", isExpanded: groupExpanded("recommendedSections")) { recommendedSectionRows }
    }

    @ViewBuilder private var recommendedSectionRows: some View {
            #if os(iOS)
            SectionManagementPreviewCard(
                area: .recommend,
                homeFeedGrouping: .resolved(storedHomeFeedGrouping),
                enabledFeedPlatforms: previewEnabledFeedPlatforms
            )
            #endif
            Picker("分组方式", selection: Binding<HomeFeedGrouping>(
                get: { .resolved(storedHomeFeedGrouping) },
                set: { storedHomeFeedGrouping = $0.rawValue }
            )) {
                ForEach(HomeFeedGrouping.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            ForEach(orderedPlatformFeedRows) { block in
                homeFeedRow(block)
            }
            Text("默认打开当前平台，其余四个平台关闭；打开后推荐页会出现该平台推荐页的整块内容（网易云为推荐歌单）。只剩一个平台时无法关闭，需要先打开别的平台。横屏分组将平台横排固定在顶部，点选后只显示该平台。点右侧三个点可调整平台的显示顺序。")
                .font(.footnote)
                .foregroundStyle(.secondary)
    }

    /// 三点按钮的圆底：iOS 26 起用 `glassEffect`，旧系统退回材质圆。
    @ViewBuilder
    private var dragHandleSurface: some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            Circle().fill(.clear).appGlassEffect(.regular, in: Circle())
        } else {
            Circle().fill(.clear).appMaterial(.regularMaterial, in: Circle())
        }
        #else
        Circle().fill(.regularMaterial)
        #endif
    }

    private func reorderRow(_ key: String, title: String, isOn: Binding<Bool>,
                            toggleLocked: Bool = false, store: @escaping () -> ReorderStore) -> some View {
        let current = store()
        return HStack {
            Toggle(title, isOn: isOn)
                .disabled(toggleLocked)
            Menu {
                ForEach(RowMove.allCases, id: \.self) { move in
                    Button {
                        moveRow(key, move, store: store())
                    } label: {
                        Label(L(move.rawValue), systemImage: move.symbol)
                    }
                    .disabled(!canMove(key, move, store: current))
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background { dragHandleSurface }
                    .frame(width: 44, height: 32)
                    .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("调整顺序：\(title)")
        }
        #if os(iOS)
        .listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 16))
        #endif
    }

    private func sectionRow(_ key: String) -> some View {
        // 「我的」是兜底板块：其它四个（推荐/精选/漫游/搜索）全部关闭后才允许关闭它，
        // 否则底栏会无处可去，设置页本身也会跟着一起被关掉。
        let locked = key == "library" && !settings.otherSectionsAllOff
        return reorderRow(key, title: tabTitle(key), isOn: binding(for: key),
                          toggleLocked: locked, store: { tabStore })
    }

    private func librarySectionRow(_ key: String) -> some View {
        reorderRow(key, title: libraryRowTitle(key), isOn: libraryRowBinding(for: key), store: { libraryStore })
    }

    #if os(iOS)
    @State private var borrowedQualityTag: String?
    @State private var confirmedMemberPlatforms: [MusicPlatform] = []
    #endif

    private func qualityPlatform(accounts: [SavedPlaybackAccount]) -> MusicPlatform? {
        let active = account.activePlatform
        guard playbackSources.mode == .accounts else { return active }
        let saved = accounts.filter { $0.isMember == true }.map { $0.platform.platform }
        #if os(iOS)
        let members = (confirmedMemberPlatforms + saved).filter { $0 != active }
        if let tag = borrowedQualityTag,
           let actual = members.first(where: { $0.source.displayTag == tag }) { return actual }
        return members.first
        #else
        return saved.first
        #endif
    }

    /// 自定义音源背后接的平台（聆澜同时接网易云 / QQ / 酷狗），决定音质叫法。
    private var customSourcePlatforms: [MusicPlatform] {
        var platforms: [MusicPlatform] = []
        for source in customSources.enabledSources {
            for key in (source.capabilities ?? [:]).keys {
                guard let platform = MusicPlatform(lxKey: key), !platforms.contains(platform) else { continue }
                platforms.append(platform)
            }
        }
        return platforms
    }

    /// 这个模式下音质可能来自哪些平台：决定列表里收哪些档位、每档怎么叫。
    private var qualityPlatforms: [MusicPlatform?] {
        if playbackSources.mode == .custom {
            let platforms = customSourcePlatforms
            return platforms.isEmpty ? [nil] : platforms.map { Optional($0) }
        }
        guard playbackSources.mode != .official else { return [account.activePlatform] }
        // Read saved accounts once for all three pickers, including their binding getters.
        let accounts = playbackSources.savedAccounts(excluding: account.activePlatform.source)
        var list: [MusicPlatform?] = [qualityPlatform(accounts: accounts)]
        for platform in accounts.map(\.platform.platform) where !list.contains(platform) { list.append(platform) }
        for platform in customSourcePlatforms where !list.contains(platform) { list.append(platform) }
        return list
    }

    private func clamped(_ quality: AudioQuality, in options: [AudioQuality]) -> AudioQuality? {
        options.last { $0.qualityRank <= quality.qualityRank }
    }

    private func wifiAudioQualityBinding(_ options: [AudioQuality]) -> Binding<AudioQuality?> {
        Binding(
            get: { clamped(settings.audioQualityWifi, in: options) },
            set: { newValue in
                guard let newValue, settings.audioQualityWifi != newValue else { return }
                settings.audioQualityWifi = newValue
                if !DownloadManager.shared.network.cellular {
                    PlayerService.shared.reloadCurrentTrackForQualityChange()
                }
            }
        )
    }

    private func cellularAudioQualityBinding(_ options: [AudioQuality]) -> Binding<AudioQuality?> {
        Binding(
            get: { clamped(settings.audioQualityCellular, in: options) },
            set: { newValue in
                guard let newValue, settings.audioQualityCellular != newValue else { return }
                settings.audioQualityCellular = newValue
                if DownloadManager.shared.network.cellular {
                    PlayerService.shared.reloadCurrentTrackForQualityChange()
                }
            }
        )
    }

    private func downloadQualityBinding(_ options: [AudioQuality]) -> Binding<AudioQuality?> {
        Binding(
            get: { clamped(settings.downloadQuality, in: options) },
            set: { if let value = $0 { settings.downloadQuality = value } }
        )
    }

    private var settingsForm: some View {
        Form {
            #if os(iOS)
            switch category {
            case .playback:
                playbackSection
                effectsSection
            case .sources: CustomSourcesSection(presentation: customSourcesPresentation)
            case .player: playerSection
            case .appearance: appearanceSection
            case .sections: navigationSections
            case .general: generalSection
            case .accounts: accountSections
            case .storage, .about: EmptyView() // 首页直接进入现有详情页
            }
            #else
            if isSearchingSettings && !hasAnyMatchingSection {
                Section {
                    if #available(iOS 17.0, macOS 14.0, *) {
                        ContentUnavailableView.search(text: trimmedSearchQuery)
                    } else {
                        Text("未找到“\(trimmedSearchQuery)”相关设置")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    }
                }
            }

            if matchesPlaybackSection { playbackSection }
            if matchesCustomSourcesSection { CustomSourcesSection(presentation: customSourcesPresentation) }
            if matchesSectionManagement {
            Section("板块管理") {
                if matchesHomeTabsGroup {
                DisclosureGroup("底栏管理", isExpanded: groupExpanded("homeTabs")) {
                    ForEach(orderedTabs, id: \.self) { tab in
                        sectionRow(tab)
                    }
                    Text("使用右侧菜单调整侧边栏顺序；关闭的板块不会显示。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                }
                if matchesRecommendedSectionsGroup {
                recommendedSectionsSection
                }
                if matchesLibraryRowsGroup {
                DisclosureGroup("我的音乐板块", isExpanded: groupExpanded("libraryRows")) {
                    ForEach(orderedLibraryRows, id: \.self) { key in
                        librarySectionRow(key)
                    }
                }
                }
                if matchesLibraryPlaylistsGroup {
                DisclosureGroup("主页歌单展示", isExpanded: groupExpanded("libraryPlaylists")) {
                    Toggle("展示创建的歌单", isOn: $libraryShowsCreatedPlaylists)
                    Toggle("展示收藏的歌单", isOn: $libraryShowsCollectedPlaylists)
                    Toggle("我喜欢的音乐显示在创建的歌单", isOn: $settings.showLikedInCreated)
                    Toggle("展示其他已登录账号的歌单", isOn: $libraryShowsOtherAccountsPlaylists)
                    if libraryShowsOtherAccountsPlaylists {
                        ForEach(otherAccountsForPlaylists, id: \.key) { entry in
                            Toggle(isOn: otherAccountToggle(entry)) {
                                Text("\(entry.platform.displayName) · \(entry.accountLabel)")
                                    .font(.system(size: 14))
                            }
                        }
                    }
                }
                }
            }
            }
            if matchesPlayerSection { playerSection }
            if matchesAppearanceSection { appearanceSection }
            if matchesStorageSection {
            Section("存储") {
                NavigationLink(value: SettingsPage.storage) {
                    Label("存储空间", systemImage: "internaldrive")
                }
            }
            }

            #if os(macOS)
            if matchesGeneralSection {
            Section("通用") {
                Toggle("在菜单栏显示", isOn: $showMenuBarPlayer)
                NavigationLink(value: SettingsPage.shortcuts) {
                    Label("快捷键", systemImage: "keyboard")
                }
            }
            }
            #endif

            if matchesSyncSection {
            SyncSettingsSection()
            }

            if matchesAccountSection { accountSections }
            if matchesAboutSection {
            Section {
                NavigationLink(value: SettingsPage.about) {
                    HStack {
                        Text("关于")
                        Spacer()
                        Text("Antunes · \(appVersionAndBuild)")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settingsAboutButton")
            }
            }
            #endif
        }
        .formStyle(.grouped)
        #if os(iOS)
        .background {
            if searchTarget == nil || located {
                SettingsScrollPosition(key: "settings.category.\(category.rawValue).scrollY",
                                       restoreOffset: searchTarget == nil)
            }
        }
        .onReceive(PlayerService.shared.$borrowedPlatform
            .combineLatest(PlayerService.shared.$customSourcePlatform)
            .map { borrowed, custom in custom == nil ? borrowed : nil }
            .removeDuplicates()) { tag in
                if borrowedQualityTag != tag { borrowedQualityTag = tag }
            }
        #else
        .searchable(text: $searchText, prompt: "搜索设置")
        #endif
        .sheet(isPresented: $showAddAccount) {
            LoginSheet()
                .environmentObject(account)
                .environmentObject(toasts)
        }
        #if os(iOS)
        .alert("自定义个人简介", isPresented: Binding(
            get: { editingProfileBioFor != nil },
            set: { if !$0 { editingProfileBioFor = nil } }
        ), presenting: editingProfileBioFor) { bioKey in
            TextField(profileBioPlatform(for: bioKey) == .netease ? "留空使用网易云音乐简介" :
                "留空使用会员信息", text: $profileBioDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                if bioKey.hasPrefix("qq:") {
                    guard qqAuth.isLoggedIn, "qq:\(qqAuth.uin)" == bioKey else { return }
                    settings.setCustomProfileBio(profileBioDraft, forKey: bioKey)
                } else if profileBioPlatform(for: bioKey).isExtraPlatform {
                    guard extraAuth.isLoggedIn, extraAuth.activeAccountID == bioKey else { return }
                    settings.setCustomProfileBio(profileBioDraft, forKey: bioKey)
                } else if let userID = Int(bioKey), account.authenticatedAccountID == userID {
                    settings.setCustomProfileBio(profileBioDraft, forKey: bioKey)
                }
            }
        } message: { bioKey in
            Text("仅修改当前账号在本机的简介，不会更新\(profileBioPlatform(for: bioKey).displayName)上的资料。")
        }
        #endif
        #if os(macOS)
        .navigationDestination(for: SettingsPage.self) { page in
            Group {
                switch page {
                case .storage:
                    StorageSpaceView {
                        openDestination(.downloaded)
                    }
                case .about:
                    AboutView()
                case .shortcuts:
                    ShortcutSettingsView()
                }
            }
            .navigationBarBackButtonHidden()
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    switch page {
                    case .storage: Text("存储空间").font(.headline)
                    case .about: Text("关于").font(.headline)
                    case .shortcuts: Text("快捷键").font(.headline)
                    }
                }
            }
        }
        #endif
    }

    @ViewBuilder private var playbackSection: some View {
        if matchesSearch("播放与音效", "播放") || matchesPlaybackSourceRow {
            Section {
                LabeledContent {
                    Picker("播放来源", selection: playbackSourceMode) {
                        ForEach(PlaybackSources.Mode.allCases, id: \.rawValue) { mode in
                            Text(mode.title)
                                .lineLimit(1)
                                .tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                } label: {
                    HStack(spacing: 4) {
                        Text("播放来源")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Button {
                            playbackSourcesInfoPresented = true
                        } label: {
                            Text("!")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 18, height: 18)
                                .background(Circle().fill(Color.accentColor.opacity(0.14)))
                                .padding(.horizontal, 4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看全部播放来源说明")
                        .accessibilityIdentifier("settingsPlaybackSourcesInfoButton")
                    }
                }
                .id("播放来源")
            } header: {
                #if os(iOS)
                Text("播放与音质")
                #else
                Text("播放")
                #endif
            } footer: {
                Text("请点开播放来源旁的注意按钮，每个方式分别适用不同的人群，认真阅读并选择适合您的播放方式")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        Section {
            if matchesSearch("播放与音效", "播放") || matchesQualityRows {
            let platforms = qualityPlatforms
            let options = playbackSources.mode == .custom ? customSources.selectableQualities : AudioQuality.choices(for: platforms)
            if options.isEmpty {
                let message = playbackSources.mode == .custom
                    ? (customSources.hasEnabledSources ? "未检测到可用音质" : "未启用自定义音源")
                    : "无可用会员平台"
                LabeledContent("Wi-Fi 音质", value: message)
                .id("Wi-Fi 音质")
                LabeledContent("移动数据音质", value: message)
                .id("移动数据音质")
                LabeledContent("下载音质", value: message)
                .id("下载音质")
            } else {
                Picker("Wi-Fi 音质", selection: wifiAudioQualityBinding(options)) {
                    ForEach(options) { quality in Text(AudioQuality.label(for: quality, platforms: platforms)).tag(Optional(quality)) }
                    if clamped(settings.audioQualityWifi, in: options) == nil { Text("请选择").tag(nil as AudioQuality?) }
                }.accessibilityIdentifier("settingsAudioQualityWifi")
                .id("Wi-Fi 音质")
                Picker("移动数据音质", selection: cellularAudioQualityBinding(options)) {
                    ForEach(options) { quality in Text(AudioQuality.label(for: quality, platforms: platforms)).tag(Optional(quality)) }
                    if clamped(settings.audioQualityCellular, in: options) == nil { Text("请选择").tag(nil as AudioQuality?) }
                }.accessibilityIdentifier("settingsAudioQualityCellular")
                .id("移动数据音质")
                Picker("下载音质", selection: downloadQualityBinding(options)) {
                    ForEach(options) { quality in Text(AudioQuality.label(for: quality, platforms: platforms)).tag(Optional(quality)) }
                    if clamped(settings.downloadQuality, in: options) == nil { Text("请选择").tag(nil as AudioQuality?) }
                }.accessibilityIdentifier("settingsDownloadQuality")
                .id("下载音质")
            }
            }
            #if os(iOS)
            if matchesSearch("播放与音效", "播放") || matchesPreferLocalRow {
            Toggle(isOn: $settings.preferLocal) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地优先")
                    Text("开启后优先播放已下载的歌曲，不受播放音质限制。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .id("本地优先")
            }
            if matchesSearch("播放与音效", "播放") || matchesPreloadRows {
                Stepper(value: $settings.preloadCount, in: SettingsManager.preloadCountRange) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("提前预加载：\(settings.preloadCount) 首")
                        Text("默认 1 首（最后 20 秒加载下一首）；≥2 首时提前全量缓存后续曲目，24 小时内未被触发播放自动清除缓存")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .id("提前预加载")
                Toggle(isOn: $settings.preloadWifiOnly) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅 Wi-Fi")
                        Text("仅在使用 Wi-Fi 时提前预加载，使用数据流量时保持默认 1 首（20 秒）。建议打开此按钮，防止您的移动数据消耗过快。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .id("仅 Wi-Fi")
            }
            #endif
        }
        #if os(iOS)
        .task(id: "\(account.activePlatform.rawValue)|\(playbackSources.mode.rawValue)") {
            confirmedMemberPlatforms = []
            guard playbackSources.mode == .accounts else { return }
            let members = await playbackSources.rankedAccounts(excluding: account.activePlatform.source)
            guard !Task.isCancelled else { return }
            confirmedMemberPlatforms = members.filter { $0.isMember == true }.map { $0.platform.platform }
        }
        #endif
    }

    #if os(iOS)

    @ViewBuilder private var effectsSection: some View {
        Section {
            if matchesSearch("播放与音效", "播放") || matchesSoundEffectsRow {
            NavigationLink(value: SettingsPage.soundEffects) {
                HStack {
                    Text("音效")
                    Spacer()
                    Text(settings.soundEffectPreset.displayName)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityValue(settings.soundEffectPreset.displayName)
            .accessibilityIdentifier("settingsSoundEffectsButton")
            .id("音效")
            }
            if matchesSearch("播放与音效", "播放") || matchesSleepTimerRow {
            SleepTimerSettingsRow(player: PlayerService.shared)
            .id("睡眠定时")
            }
            if matchesSearch("播放与音效", "播放") || matchesAutoMixRow {
            NavigationLink(value: SettingsPage.autoMix) { Text("自动混音") }
            .id("自动混音")
            }
            if matchesSearch("播放与音效", "播放") || matchesResolveWatchdogRow {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("无源跳歌等待")
                    Spacer()
                    Text("\(Int(settings.resolveWatchdogSeconds.rounded())) 秒")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(
                    value: $settings.resolveWatchdogSeconds,
                    in: SettingsManager.resolveWatchdogSecondsRange,
                    step: 1
                )
                Text("切到无音源歌曲后等待几秒自动跳下一首")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id("无源跳歌等待")
            }
            if matchesSearch("播放与音效", "播放") || matchesAutoResumeRow {
            Toggle("自动续播", isOn: $settings.autoResumeOnLaunch)
            .id("自动续播")
            if settings.autoResumeOnLaunch {
                Toggle("主动暂停时不续播", isOn: $settings.autoResumeSkipsUserPause)
                Text("上一次退出是主动暂停就不出声；被系统终止或崩溃时才接着上次的进度继续播。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            }
            if matchesSearch("播放与音效", "播放") || matchesConcurrentPlaybackRow {
                Toggle("允许与其他应用同时播放", isOn: Binding(
                    get: { settings.allowConcurrentPlayback },
                    set: { settings.setConcurrentPlayback($0) }
                ))
                .id("允许与其他应用同时播放")
            }
        }
    }

    @ViewBuilder private var navigationSections: some View {
        Section {
            DisclosureGroup("底栏和播放控制条", isExpanded: groupExpanded("homeTabs")) {
                SectionManagementPreviewCard(
                    area: .dock,
                    dockStyleRaw: previewDockStyleRaw,
                    showsTabLabels: showsTabBarLabels,
                    iconWeight: bottomBarIconWeight,
                    lyricAlignment: lyricBarAlignment,
                    enabledTabs: previewEnabledTabs,
                    miniPlayerProgressEnabled: settings.miniPlayerProgressEnabled,
                    miniPlayerTrackButtonsEnabled: settings.miniPlayerTrackButtonsEnabled,
                    miniPlayerLyricsEnabled: settings.miniPlayerLyricsEnabled
                )
                Text("播放控制条")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .moveDisabled(true)
                Toggle(isOn: $settings.miniPlayerProgressEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("播放控制条进度条美化")
                        Text("在底部播放控制条中用主题色填充显示当前播放进度")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .moveDisabled(true)
                .id("播放控制条进度条美化")
                Toggle(isOn: $settings.lyricProgressFillEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("歌词进度填充")
                        Text("在歌词胶囊中按当前歌曲播放百分比填充背景")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .moveDisabled(true)
                .id("歌词进度填充")
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("填充强度")
                        Spacer()
                        Text("\(Int((settings.lyricProgressFillOpacity * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $settings.lyricProgressFillOpacity,
                        in: SettingsManager.lyricProgressFillOpacityRange,
                        step: 0.01
                    )
                    Text("歌词胶囊与播放控制条进度条共用同一填充强度（5%–80%）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .moveDisabled(true)
                .id("填充强度")
                .disabled(!settings.lyricProgressFillEnabled && !settings.miniPlayerProgressEnabled)
                Toggle(isOn: $settings.miniPlayerTrackButtonsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("播放控制条切歌按钮")
                        Text("关闭后隐藏底部播放控制条的上下切歌按钮，可通过左右滑动歌曲信息切换")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .moveDisabled(true)
                .id("播放控制条切歌按钮")
                Toggle(isOn: $settings.miniPlayerLyricsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("播放控制条歌词")
                        Text("在底部播放控制条中显示当前歌词，宽度自动适应按钮布局")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .moveDisabled(true)
                .id("播放控制条歌词")

                Text("底栏")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 10)
                    .moveDisabled(true)
                Picker("底栏风格", selection: bottomBarStyle) {
                    Text("仅板块底栏").tag(BottomBarStyle.sections)
                    Text("歌词底栏").tag(BottomBarStyle.lyrics)
                    if #available(iOS 26.0, *) {
                        Text("Safari底栏").tag(BottomBarStyle.safari)
                    }
                    Text("竖式底栏").tag(BottomBarStyle.vertical)
                    Text("双播放器底栏").tag(BottomBarStyle.dual)
                    Text("实体底栏").tag(BottomBarStyle.solid)
                }
                .pickerStyle(.menu)
                .moveDisabled(true)
                .id("底栏风格")
                if bottomBarStyle.wrappedValue != .safari && matchesTabBarLabelsRow {
                    Toggle("底栏文字", isOn: $showsTabBarLabels)
                        .moveDisabled(true)
                        .id("底栏文字")
                }
                Picker("底栏图标粗细", selection: $bottomBarIconWeight) {
                    Text("细").tag("thin")
                    Text("粗").tag("bold")
                }
                .pickerStyle(.menu)
                .moveDisabled(true)
                .id("底栏图标粗细")
                if bottomBarStyle.wrappedValue == .lyrics && matchesBottomBarLyricsRow {
                    Picker("底栏歌词对齐", selection: $lyricBarAlignment) {
                        Text("居左").tag("left")
                        Text("居中").tag("center")
                        Text("居右").tag("right")
                    }
                    .moveDisabled(true)
                    .id("底栏歌词对齐")
                }
                if dualPlayerBar {
                    Text("轻点一行选中播放器，长按右下角统一播放键可调节音量、平衡或互换主副。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(orderedTabs, id: \.self) { tab in
                    sectionRow(tab)
                }
                if bottomBarStyle.wrappedValue == .vertical {
                    Text("轻点右下角圆钮展开或收起板块，长按切换账号。板块从上到下按这里的顺序排列。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if bottomBarStyle.wrappedValue == .safari {
                    Text("收缩后，播放键右侧显示最右边的板块。若为「我的」，则显示当前账号头像。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("点右侧的三个点调整板块顺序。「我的」可自由移动，其他板块全部关闭后才可关闭。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("板块管理")
        }

        Section {
            recommendedSectionsSection.id("推荐页板块")
        }

        Section {
            DisclosureGroup("我的音乐板块", isExpanded: groupExpanded("libraryRows")) {
                SectionManagementPreviewCard(
                    area: .library,
                    enabledLibraryRows: previewEnabledLibraryRows
                )
                ForEach(orderedLibraryRows, id: \.self) { key in
                    librarySectionRow(key)
                }
                Text("点右侧三个点可移到顶部、上移、下移、移到底部（顺序即“我的”页里从上到下的顺序）；关掉的项不再出现在“我的”页。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .id("我的音乐板块")
        }

        Section {
            DisclosureGroup("主页歌单展示", isExpanded: groupExpanded("libraryPlaylists")) {
                Toggle("展示创建的歌单", isOn: $libraryShowsCreatedPlaylists)
                Toggle("展示收藏的歌单", isOn: $libraryShowsCollectedPlaylists)
                Toggle("我喜欢的音乐显示在创建的歌单", isOn: $settings.showLikedInCreated)
                Toggle("展示其他已登录账号的歌单", isOn: $libraryShowsOtherAccountsPlaylists)
                if libraryShowsOtherAccountsPlaylists {
                    ForEach(otherAccountsForPlaylists, id: \.key) { entry in
                        Toggle(isOn: otherAccountToggle(entry)) {
                            Text("\(entry.platform.displayName) · \(entry.accountLabel)")
                                .font(.system(size: 14))
                        }
                    }
                    if otherAccountsForPlaylists.isEmpty {
                        Text("没有其他已保存账号。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("关掉后“我的”页不再显示对应的歌单分组，歌单本身不会被删除。打开“展示其他已登录账号的歌单”后，其他已保存账号创建的歌单也会出现在“创建的歌单”里（用各自账号的凭证实时读取，不会切换当前账号）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .id("主页歌单展示")
        }

        Section {
            DisclosureGroup("右上角功能管理", isExpanded: groupExpanded("quickActions")) {
                SectionManagementPreviewCard(
                    area: .topRight,
                    showQuickAccount: showQuickAccount,
                    showQuickMessages: showQuickMessages,
                    showQuickSearch: showQuickSearch
                )
                Toggle("切换账号", isOn: $showQuickAccount)
                Toggle("搜索按钮", isOn: $showQuickSearch)
                Toggle("私信", isOn: $showQuickMessages)
            }
            .id("右上角功能管理")
        } footer: {
            Text("板块管理自由度极高，配合“主页外观”，您能够在此打造专属于您个性化的界面")
        }
    }

    private var previewDockStyleRaw: String {
        switch bottomBarStyle.wrappedValue {
        case .sections: return "sections"
        case .lyrics: return "lyrics"
        case .safari: return "safari"
        case .vertical: return "vertical"
        case .dual: return "dual"
        case .solid: return "solid"
        }
    }

    private var previewEnabledTabs: [(key: String, title: String, icon: String)] {
        let iconMap: [String: String] = [
            "home": "house",
            "explore": "square.grid.2x2",
            "fm": "dot.radiowaves.left.and.right",
            "search": "magnifyingglass",
            "library": "person"
        ]
        let list = orderedTabs.filter { binding(for: $0).wrappedValue }.map { key in
            (key: key, title: tabTitle(key), icon: iconMap[key] ?? "circle")
        }
        return list.isEmpty ? [(key: "library", title: String(localized: "我的", bundle: AppLanguage.bundle), icon: "person")] : list
    }

    private var previewEnabledFeedPlatforms: [HomeFeedBlock] {
        let enabled = enabledHomeFeedBlocks
        let list = orderedPlatformFeedRows.filter { enabled.contains($0) }
        return list.isEmpty ? [.netease] : list
    }

    private var previewEnabledLibraryRows: [(key: String, title: String, icon: String)] {
        let iconMap: [String: String] = [
            "liked": "heart.fill",
            "localPlaylists": "square.stack.3d.up.fill",
            "daily": "calendar",
            "recents": "clock.fill",
            "collections": "star.fill",
            "downloads": "arrow.down.circle.fill",
            "cloud": "cloud.fill",
            "rank": "chart.bar.fill"
        ]
        return orderedLibraryRows.filter { libraryRowBinding(for: $0).wrappedValue }.map { key in
            (key: key, title: libraryRowTitle(key), icon: iconMap[key] ?? "music.note")
        }
    }

    @ViewBuilder private var generalSection: some View {
        Section {
            Picker("语言", selection: $settings.appLanguage) {
                ForEach(AppLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }
            .id("语言")
            Toggle("触控反馈", isOn: $touchFeedback)
                .onChange(of: touchFeedback) { enabled in
                    if enabled { AppTouchFeedback.perform() }
                }
                .id("触控反馈")
            if MusicHapticsEngine.isSupported {
                Toggle(isOn: $settings.musicHapticsEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("音乐触感（实验性功能）")
                        Text("播放时跟随人声、伴奏与节奏震动（仅 iPhone）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .id("音乐触感（实验性功能）")
                if settings.musicHapticsEnabled {
                    Picker("触感内容", selection: $settings.musicHapticsMode) {
                        ForEach(MusicHapticsMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Picker("触感强度", selection: $settings.musicHapticsIntensity) {
                        ForEach(MusicHapticsIntensity.allCases) { level in
                            Text(level.title).tag(level)
                        }
                    }
                }
            }
            Toggle(isOn: $settings.force120Hz) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("强制 120 帧")
                    Text("在支持 ProMotion 的设备上前台锁定高刷新率，关闭后交由系统自适应")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .id("强制 120 帧")
            Toggle("点击搜索自动弹出键盘", isOn: $settings.searchAutoKeyboard)
                .id("点击搜索自动弹出键盘")
            Toggle("播放时播放器页面屏幕常亮", isOn: $settings.keepPlayerScreenOn)
                .id("播放时播放器页面屏幕常亮")
            Picker("冷启动板块", selection: $startTab) {
                Text("自动（第一个板块）").tag("auto")
                ForEach(orderedTabs, id: \.self) { tab in
                    Text(tabTitle(tab)).tag(tab)
                }
            }
            .id("冷启动板块")
            carPlaySetting
                .id("CarPlay")
        }
        Section {
            DurationReportHeaderRow(isOn: $settings.durationReportEnabled)
                .id("听歌时长上报")
            if settings.durationReportEnabled {
                DurationReportPlatformRow(title: "网易云音乐", platform: .netease, isOn: $settings.durationReportNetease)
                DurationReportPlatformRow(title: "QQ 音乐", platform: .qq, isOn: $settings.durationReportQQ)
                DurationReportPlatformRow(title: "汽水音乐", platform: .qishui, isOn: $settings.durationReportQishui)
                DurationReportPlatformRow(title: "酷狗音乐", platform: .kugou, isOn: $settings.durationReportKugou)
            }
        }
        SyncSettingsSection()
            .id("iCloud 同步")
    }
    #endif

    @ViewBuilder private var bottomActionsLink: some View {
        #if os(iOS)
        NavigationLink(value: SettingsPage.bottomActions) { bottomActionsLabel }
        #else
        NavigationLink { PlayerBottomActionsSettingsView() } label: { bottomActionsLabel }
        #endif
    }

    private var bottomActionsLabel: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("底部常用功能管理")
                Text("仅作用于默认播放器，Apple Music播放器保持原生布局")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(settings.playerBottomActions.count) 个")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var playerSection: some View {
        let showPlayerPage = matchesSearch("播放器", "播放器页面") || matchesMotionCoverRow || matchesAppleMusicPlayerRow || matchesLandscapeAutoRow || matchesChorusPositioningRow || matchesBottomActionsRow
        if showPlayerPage {
            Section("播放器页面") {
                if matchesSearch("播放器", "播放器页面") || matchesMotionCoverRow {
                    Toggle(isOn: $settings.motionCoverEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("动态封面")
                            Text("用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页与专辑页中显示")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("动态封面")
                }
                if matchesSearch("播放器", "播放器页面") || matchesAppleMusicPlayerRow {
                    Toggle(isOn: $settings.appleMusicPlayerEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple Music播放器")
                            Text("开启后将播放页替换为 Apple Music 风格播放器，关闭则保留默认播放器")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("Apple Music播放器")
                }
                if matchesSearch("播放器", "播放器页面") || matchesLandscapeAutoRow {
                    Toggle(isOn: $settings.landscapeAutoNowPlaying) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("横屏自动全屏播放")
                            Text("转横屏时自动打开全屏播放页，转回竖屏自动关闭")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("横屏自动全屏播放")
                }
                if matchesSearch("播放器", "播放器页面") || matchesChorusPositioningRow {
                    Picker("副歌定位", selection: $settings.chorusDisplayMode) {
                        ForEach(ChorusDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .id("副歌定位")
                }
                if matchesSearch("播放器", "播放器页面") || matchesBottomActionsRow {
                    bottomActionsLink
                        .accessibilityIdentifier("playerBottomActionsSettingsLink")
                        .id("底部常用功能管理")
                }
            }
        }
        let showSystemPlayer = matchesSearch("播放器", "系统播放器") || matchesLockScreenArtworkRow || matchesSystemPlayerLyricsRow
        if showSystemPlayer {
            Section("系统播放器") {
                if matchesSearch("播放器", "系统播放器") || matchesLockScreenArtworkRow {
                    Toggle(isOn: $settings.lockScreenArtworkEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("系统锁屏全屏封面")
                            Text("在支持的锁定屏幕上显示全屏静态封面。视频由封面在本机生成并缓存，最多占用 100 MiB。实际展示由系统及辅助功能设置决定。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("系统锁屏全屏封面")
                }
                #if os(iOS)
                if matchesSearch("播放器", "系统播放器") || matchesSystemPlayerLyricsRow {
                    Toggle(isOn: $settings.systemPlayerLyricsEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("系统播放器歌词")
                            Text("关闭后，锁屏和控制中心第一行显示歌名，第二行显示歌手。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id("系统播放器歌词")
                }
                #endif
            }
        }
        #if os(iOS)
        Section("歌单封面风格") {
            Picker("竖屏歌单封面风格", selection: coverPreference.portraitSelection) {
                collectionCoverOptions
            }
            .id("竖屏歌单封面风格")
            Picker("横屏歌单封面风格", selection: coverPreference.landscapeSelection) {
                Text("Cover Flow").tag("coverFlow")
                collectionCoverOptions
                Text("渐变封面流光").tag("gradientFlow")
            }
            .id("横屏歌单封面风格")
        }
        #endif
    }

    @ViewBuilder private var appearanceSection: some View {
        Section("外观") {
            #if os(iOS)
            Picker("主页风格", selection: $libraryLayoutStyle) {
                Text("列表主页").tag("list")
                Text("大图主页").tag("bigCover")
            }
            .pickerStyle(.menu)
            .id("主页风格")
            if matchesLibraryGlassRow {
            Toggle(isOn: $libraryGlassOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全局玻璃以及壁纸")
                    Text(customGlass ? "使用自建磨砂玻璃" : "自动按设备选：iOS 26+ 液态玻璃，其余磨砂")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: libraryGlassOn) { enabled in
                if enabled && UserDefaults.standard.object(forKey: "libraryWallpaperAllTabs") == nil {
                    UserDefaults.standard.set(true, forKey: "libraryWallpaperAllTabs")
                }
            }
            .id("全局玻璃以及壁纸")
            }
            if matchesCustomGlassRow {
                Toggle(isOn: $customGlass) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自建玻璃")
                        Text("在整个应用中使用 Anyu 风格的磨砂玻璃")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("customGlassToggle")
                .id("自建玻璃")
                if customGlass {
                    CustomGlassStrengthRow()
                }
            }
            #endif
            if matchesAmbientRow {
            Toggle("平台主题色", isOn: $settings.platformColors)
            .id("平台主题色")
            CustomThemeColorRow()
            .id("自定义主题色")
            Toggle("主界面环境色", isOn: $settings.showMainWindowAmbientBackground)
            .id("主界面环境色")
            if settings.showMainWindowAmbientBackground {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("背景色强度")
                        Spacer()
                        Text("\(Int(settings.mainWindowAmbientBackgroundIntensity * 100))%")
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: $settings.mainWindowAmbientBackgroundIntensity,
                        in: SettingsManager.mainWindowAmbientBackgroundIntensityRange,
                        step: 0.1
                    )
                    HStack {
                        Text("50%")
                        Spacer()
                        Text("150%")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            }
            #if os(macOS)
            if matchesMacAppearanceRows {
            Toggle("点击封面打开专辑", isOn: $settings.openAlbumOnArtworkClick)
            Toggle("显示歌词翻译", isOn: $settings.showLyricsTranslation)
            Toggle("逐字歌词（卡拉OK）", isOn: $settings.verbatimLyrics)
            Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
            if settings.showDesktopLyrics {
                Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
            }
            Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            #endif
            if matchesAppearanceThemeRow {
            Picker("主题", selection: $settings.appearance) {
                ForEach(AppAppearance.allCases) { appearance in
                    Text(appearance.displayName).tag(appearance)
                }
            }
            .id("主题")
            }
            #if os(macOS)
            if matchesAnnotationRow {
            Picker("日文歌词读音", selection: $settings.lyricsAnnotation) {
                ForEach(LyricsAnnotation.allCases) { annotation in
                    Text(annotation.displayName).tag(annotation)
                }
            }
            .id("日文歌词读音")
            Text("罗马音在歌词上方另起一行，汉字读音把假名标在汉字正上方；缺少官方罗马音时自动生成读音")
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            #endif
            if matchesFontScaleRow {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("全局字体大小")
                    Spacer()
                    Text("\(Int((settings.uiFontScale * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if abs(settings.uiFontScale - 1) > 0.01 {
                        Button("恢复默认") {
                            settings.uiFontScale = 1
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                    }
                }
                Slider(
                    value: $settings.uiFontScale,
                    in: SettingsManager.uiFontScaleRange,
                    step: 0.05
                )
                Text("等比例缩放界面文字（不影响歌词大小）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .id("全局字体大小")
            }
        }
        #if os(iOS)
        if libraryGlassOn && matchesWallpaperRow {
            WallpaperSettingsSection().id("壁纸")
        }
        #endif
    }

    @ViewBuilder private var accountSections: some View {
        Section("账号") {
            if extraAuth.isLoggedIn, let platform = extraAuth.activePlatform {
                HStack(spacing: 10) {
                    accountRowAvatar(URL(string: extraAuth.avatarURL))
                    Text(extraAuth.nickname.isEmpty ? "\(platform.displayName)用户" : extraAuth.nickname)
                    if AccountSessionHealth.isExpired(platform: platform, id: extraAuth.userID) {
                        Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                    }
                    Text("当前账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(platform.shortBadge)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #if os(iOS)
                if !extraAuth.activeAccountID.isEmpty {
                    let key = extraAuth.activeAccountID
                    let bio = settings.customProfileBio(forKey: key)
                    Button {
                        profileBioDraft = bio
                        editingProfileBioFor = key
                    } label: {
                        Text(bio.isEmpty ? "自定义个人简介" : bio)
                            .font(.subheadline)
                            .foregroundStyle(bio.isEmpty ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 36)
                    }
                }
                #endif
            } else if let profile = account.profile {
                HStack(spacing: 10) {
                    accountRowAvatar(profile.avatarUrl?.resizedImageURL(64))
                    Text(profile.nickname)
                    if AccountSessionHealth.isExpired(platform: .netease, id: String(profile.userId)) {
                        Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                    }
                    Text("当前账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("网易云")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #if os(iOS)
                if let userID = account.authenticatedAccountID, userID > 0 {
                    let key = String(userID)
                    let bio = settings.customProfileBio(forKey: key)
                    Button {
                        profileBioDraft = bio
                        editingProfileBioFor = key
                    } label: {
                        Text(bio.isEmpty ? "自定义个人简介" : bio)
                            .font(.subheadline)
                            .foregroundStyle(bio.isEmpty ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 36)
                    }
                }
                #endif
            } else if qqAuth.isLoggedIn {
                HStack(spacing: 10) {
                    accountRowAvatar(URL(string: qqAuth.avatarURL))
                    Text(qqAuth.nickname.isEmpty ? "QQ音乐用户" : qqAuth.nickname)
                    if AccountSessionHealth.isExpired(platform: .qq, id: qqAuth.uin) {
                        Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                    }
                    Text("当前账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("QQ 音乐")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                #if os(iOS)
                if !qqAuth.uin.isEmpty {
                    let key = "qq:\(qqAuth.uin)"
                    let bio = settings.customProfileBio(forKey: key)
                    Button {
                        profileBioDraft = bio
                        editingProfileBioFor = key
                    } label: {
                        Text(bio.isEmpty ? "自定义个人简介" : bio)
                            .font(.subheadline)
                            .foregroundStyle(bio.isEmpty ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.leading, 36)
                    }
                }
                #endif
            } else {
                Text("未登录")
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            let totalSavedCount = account.savedAccounts.count + qqAuth.savedAccounts.count + extraAuth.savedAccounts.count
            ForEach(account.savedAccounts.filter { !account.hasAuthCookie || $0.id != account.authenticatedAccountID }) { saved in
                let key = "ne:\(saved.id)"
                HStack {
                    Button {
                        switchingAccount = key
                        Task {
                            defer { switchingAccount = nil }
                            do { try await account.switchSavedAccount(saved.id) }
                            catch { toasts.show(String(localized: "切换失败，当前账号未更改：\(error.localizedDescription)", bundle: AppLanguage.bundle)) }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            accountRowAvatar(saved.avatarUrl?.resizedImageURL(64))
                            Text(saved.nickname.isEmpty ? String(localized: "网易云账号", bundle: AppLanguage.bundle) : saved.nickname)
                            if AccountSessionHealth.isExpired(platform: .netease, id: String(saved.id)) {
                                Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                            }
                            Spacer()
                            Text("网易云")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(switchingAccount != nil)
                    if switchingAccount == key { ProgressView() }
                    Button(role: .destructive) {
                        do { try account.removeSavedAccount(saved.id) }
                        catch { toasts.show(error.localizedDescription) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("移除此账号")
                    .disabled(switchingAccount != nil)
                }
            }
            ForEach(qqAuth.savedAccounts.filter { !qqAuth.isLoggedIn || $0.id != qqAuth.uin }) { saved in
                let key = "qq:\(saved.id)"
                HStack {
                    Button {
                        switchingAccount = key
                        Task {
                            defer { switchingAccount = nil }
                            do {
                                try await qqAuth.switchAccount(saved.id)
                                toasts.show("✓ 已切换至 QQ 音乐")
                            } catch {
                                toasts.show(String(localized: "切换失败，当前账号未更改：\(error.localizedDescription)", bundle: AppLanguage.bundle))
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            accountRowAvatar(URL(string: saved.avatarURL))
                            Text(saved.nickname.isEmpty ? "QQ音乐用户" : saved.nickname)
                            if AccountSessionHealth.isExpired(platform: .qq, id: saved.id) {
                                Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                            }
                            Spacer()
                            Text("QQ 音乐")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(switchingAccount != nil)
                    if switchingAccount == key { ProgressView() }
                    Button(role: .destructive) {
                        do { try qqAuth.removeSavedAccount(saved.id) }
                        catch { toasts.show(error.localizedDescription) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("移除此账号")
                    .disabled(switchingAccount != nil)
                }
            }
            ForEach(extraAuth.savedAccounts.filter { !extraAuth.isLoggedIn || $0.id != extraAuth.activeAccountID }) { saved in
                let key = saved.id
                HStack {
                    Button {
                        switchingAccount = key
                        Task {
                            defer { switchingAccount = nil }
                            do {
                                try await extraAuth.switchAccount(saved.id)
                                toasts.show("✓ 已切换至 \(saved.platform.displayName)")
                            } catch {
                                toasts.show(String(localized: "切换失败，当前账号未更改：\(error.localizedDescription)", bundle: AppLanguage.bundle))
                            }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            accountRowAvatar(URL(string: saved.avatarURL))
                            Text(saved.nickname.isEmpty ? "\(saved.platform.displayName)用户" : saved.nickname)
                            if AccountSessionHealth.isExpired(platform: saved.platform, id: saved.userID) {
                                Text("（登录过期，请重新登录）").font(.caption).foregroundStyle(.orange)
                            }
                            Spacer()
                            Text(saved.platform.shortBadge)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(switchingAccount != nil)
                    if switchingAccount == key { ProgressView() }
                    Button(role: .destructive) {
                        do { try extraAuth.removeSavedAccount(saved.id) }
                        catch { toasts.show(error.localizedDescription) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("移除此账号")
                    .disabled(switchingAccount != nil)
                }
            }
            if totalSavedCount < AccountSlotPolicy.maxAccounts {
                Button("添加账号（\(totalSavedCount)/\(AccountSlotPolicy.maxAccounts)）") { showAddAccount = true }
                    .disabled(switchingAccount != nil)
                    .id("添加账号")
            } else {
                Button("重新登录已保存账号（\(AccountSlotPolicy.maxAccounts)/\(AccountSlotPolicy.maxAccounts)）") { showAddAccount = true }
                    .disabled(switchingAccount != nil)
                    .id("添加账号")
            }
            if account.profile != nil || qqAuth.isLoggedIn || extraAuth.isLoggedIn {
                Button("退出登录", role: .destructive) {
                    Task {
                        if extraAuth.isLoggedIn {
                            extraAuth.logout()
                            ToastCenter.shared.show("已退出登录")
                            return
                        }
                        if qqAuth.isLoggedIn {
                            qqAuth.logout()
                            ToastCenter.shared.show("已退出登录")
                        }
                        if account.profile != nil {
                            do { try await AccountStore.shared.logout() }
                            catch { ToastCenter.shared.show(error.localizedDescription) }
                        }
                    }
                }
                #if os(iOS)
                .disabled(switchingAccount != nil)
                #endif
            }
            // 登录数据搬运：与 Coda 同一套「剪贴板 JSON」思路，格式见 LoginTransferService。
            Button {
                do {
                    Platform.copyToPasteboard(string: try LoginTransferService.exportText())
                    toasts.show("登录数据已复制到剪贴板")
                } catch {
                    toasts.show(error.localizedDescription)
                }
            } label: {
                Label("导出登录数据到剪贴板", systemImage: "square.and.arrow.up")
            }
            .disabled(switchingAccount != nil)
            .id("导出登录数据")

            Button {
                do {
                    let count = try LoginTransferService.importText(Platform.pasteboardString ?? "")
                    toasts.show(count > 0 ? "已导入 \(count) 个账号，可在列表中启用" : "当前账号均已在本机，无需重复导入")
                } catch {
                    toasts.show(error.localizedDescription)
                }
            } label: {
                Label("从剪贴板导入登录数据", systemImage: "square.and.arrow.down")
            }
            .disabled(switchingAccount != nil)
            .id("导入登录数据")

            // 配置备份：纯配置 + 本地聚合歌单，不含登录凭证，见 ConfigBackupService。
            Button {
                do {
                    Platform.copyToPasteboard(string: try ConfigBackupService.exportText())
                    toasts.show("配置备份已复制到剪贴板")
                } catch {
                    toasts.show(error.localizedDescription)
                }
            } label: {
                Label("导出配置备份到剪贴板", systemImage: "square.and.arrow.up.on.square")
            }
            .disabled(switchingAccount != nil)
            .id("导出配置备份")

            Button {
                let text = Platform.pasteboardString ?? ""
                if let summary = ConfigBackupService.preview(text) {
                    configBackupText = text
                    configBackupPreview = summary
                } else {
                    toasts.show(ConfigBackupService.Failure.invalid.localizedDescription)
                }
            } label: {
                Label("从剪贴板导入配置备份", systemImage: "square.and.arrow.down.on.square")
            }
            .disabled(switchingAccount != nil)
            .id("导入配置备份")
            .confirmationDialog(
                "导入配置备份？",
                isPresented: Binding(
                    get: { configBackupPreview != nil },
                    set: { if !$0 { configBackupPreview = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("导入并覆盖当前配置", role: .destructive) {
                    do {
                        let count = try ConfigBackupService.importText(configBackupText)
                        toasts.show("已导入 \(count) 项配置，请重启 App 生效")
                    } catch {
                        toasts.show(error.localizedDescription)
                    }
                    configBackupPreview = nil
                }
                Button("取消", role: .cancel) { configBackupPreview = nil }
            } message: {
                if let summary = configBackupPreview {
                    Text("备份于 \(summary.exportedAt.formatted(date: .abbreviated, time: .shortened))（App \(summary.appVersion)），含 \(summary.valueCount) 项配置、\(summary.equalizerPresetCount) 个均衡器方案、\(summary.playlistCount) 个本地聚合歌单。导入前会自动保存当前配置，可回滚。")
                }
            }

            Button {
                do {
                    let count = try ConfigBackupService.rollbackPreImport()
                    toasts.show("已回滚 \(count) 项配置，请重启 App 生效")
                } catch {
                    toasts.show(error.localizedDescription)
                }
            } label: {
                Label("回滚到导入前配置", systemImage: "arrow.uturn.backward")
            }
            .disabled(switchingAccount != nil)
            .id("回滚配置备份")
        }
        Section {
            Button {
                do {
                    configExportDocument = AntunesConfigDocument(data: try SettingsConfigTransfer.exportData())
                    isExportingConfig = true
                } catch {
                    toasts.show(error.localizedDescription)
                }
            } label: {
                Label("导出配置文件", systemImage: "square.and.arrow.up")
            }
            .id("导出配置文件")

            Button {
                isImportingConfig = true
            } label: {
                Label("导入配置文件", systemImage: "square.and.arrow.down")
            }
            .id("导入配置文件")
        } header: {
            Text("配置")
        } footer: {
            Text("仅包含设置中的原生选项，不包含登录凭证、自定义壁纸、本地字体与自定义音源。")
        }
        .fileExporter(
            isPresented: $isExportingConfig,
            document: configExportDocument,
            contentType: .json,
            defaultFilename: SettingsConfigTransfer.defaultFilename
        ) { result in
            switch result {
            case .success:
                toasts.show(String(localized: "配置文件已导出", bundle: AppLanguage.bundle))
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    toasts.show(error.localizedDescription)
                }
            }
        }
        .fileImporter(
            isPresented: $isImportingConfig,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let count = try SettingsConfigTransfer.importData(data)
                    toasts.show(String(localized: "已导入 \(count) 项配置", bundle: AppLanguage.bundle))
                } catch {
                    toasts.show(error.localizedDescription)
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    toasts.show(error.localizedDescription)
                }
            }
        }
    }

    @ViewBuilder
    private func accountRowAvatar(_ url: URL?) -> some View {
        if let url {
            CachedAsyncImage(url: url, animated: false)
                .frame(width: 26, height: 26)
                .clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 22))
                .foregroundStyle(Theme.accent)
                .frame(width: 26, height: 26)
        }
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private var appBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    /// "0.1.0 (2)": version, then build in brackets, both read from the bundle.
    private var appVersionAndBuild: String {
        guard let build = appBuild, !build.isEmpty else { return appVersion }
        return "\(appVersion) (\(build))"
    }

}

#if os(macOS)
private struct SettingsToastOverlay: View {
    @ObservedObject private var toasts = ToastCenter.shared

    var body: some View {
        Group {
            if let toast = toasts.current {
                ToastView(toast: toast)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .padding(.top, 12)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .animation(.spring(duration: 0.3), value: toasts.current)
        .allowsHitTesting(false)
    }
}

/// Keep navigation and the title in the native, compact titlebar toolbar.
/// Settings scenes retain their view state when closed, so reset the path here.
struct SettingsWindowToolbar: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> ToolbarHost {
        let view = ToolbarHost()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ nsView: ToolbarHost, context: Context) {
        nsView.onClose = onClose
        nsView.updateToolbar()
    }

    final class ToolbarHost: NSView {
        var onClose: () -> Void = {}
        private var closeObserver: AnyCancellable?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            closeObserver = window.map { window in
                NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
                    .sink { [weak self] _ in self?.onClose() }
            }
            updateToolbar()
        }

        func updateToolbar() {
            guard let window, window.toolbarStyle != .unifiedCompact else { return }
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window, window.toolbarStyle != .unifiedCompact else { return }
                window.toolbarStyle = .unifiedCompact
            }
        }
    }
}
#endif


private struct PlaybackSourcesInfoSheet: View {
    let currentMode: PlaybackSources.Mode
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(PlaybackSources.Mode.allCases, id: \.rawValue) { mode in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(mode.title)
                                    .font(.headline)
                                Spacer(minLength: 8)
                                if mode == currentMode {
                                    Text("当前使用")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                }
                            }
                            Text(mode.summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(alignment: .top, spacing: 8) {
                                Text("适用人群")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.orange)
                                Text(mode.audienceHint)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(16)
            }
            .navigationTitle("播放来源说明")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #else
        .frame(width: 520, height: 640)
        #endif
    }
}

/// 自定义主题色：开关控制启用/停用（关时回到平台色/黑白，已选颜色保留），
/// 预设色板 + 系统 ColorPicker 自选，选色自动打开开关；「恢复平台色」清掉颜色。
/// 改色走 settings.customThemeColorHex 的 @Published，根视图观察
/// SettingsManager，界面即时换色。
private struct CustomThemeColorRow: View {
    @EnvironmentObject private var settings: SettingsManager

    /// 预设色板：前五个是各平台主题色，其余是常用强调色。
    private static let presets: [(name: String, hex: String)] = [
        ("网易红", "#EC4949"), ("粉红", "#FF4D6D"), ("橙色", "#F08A2E"),
        ("波点黄", "#F5B81D"), ("QQ绿", "#27C072"), ("汽水绿", "#169250"),
        ("青色", "#3FB8C4"), ("酷狗蓝", "#0099FF"), ("靛蓝", "#2D51C4"),
        ("紫色", "#6C4BE0"), ("品红", "#9B3FA8"), ("石墨", "#555B66"),
    ]

    private var isCustom: Bool { !settings.customThemeColorHex.isEmpty }

    private var pickerBinding: Binding<Color> {
        Binding(
            get: { LyricColor.color(hex: settings.customThemeColorHex) ?? Theme.accent },
            set: {
                settings.customThemeColorHex = LyricColor.hex($0)
                settings.customThemeColorEnabled = true
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自定义主题色")
                    Text(settings.customThemeColorEnabled && isCustom
                         ? "已启用，覆盖平台主题色"
                         : (isCustom ? "已停用，颜色保留，打开开关恢复" : "选一个颜色覆盖平台主题色"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if isCustom {
                    Text(settings.customThemeColorHex.uppercased())
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                ColorPicker("自定义主题色", selection: pickerBinding, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("自选主题色")
                Toggle("启用自定义主题色", isOn: $settings.customThemeColorEnabled)
                    .labelsHidden()
                    .accessibilityLabel("启用自定义主题色")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6),
                      spacing: 10) {
                ForEach(Self.presets, id: \.hex) { preset in
                    let selected = settings.customThemeColorHex.uppercased() == preset.hex
                    Button {
                        AppTouchFeedback.perform()
                        settings.customThemeColorHex = preset.hex
                        settings.customThemeColorEnabled = true
                    } label: {
                        Circle()
                            .fill(LyricColor.color(hex: preset.hex) ?? .clear)
                            .frame(height: 32)
                            .overlay {
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.35), radius: 2)
                                }
                            }
                            .overlay(Circle().strokeBorder(
                                selected ? Color.primary.opacity(0.55) : Color.black.opacity(0.08),
                                lineWidth: selected ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(preset.name)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            HStack {
                // 当前生效主题色的渐变预览（自定义/平台/黑白都如实显示）。
                Capsule().fill(Theme.accentGradient)
                    .frame(width: 56, height: 14)
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.08)))
                Spacer()
                Button("恢复平台色") {
                    AppTouchFeedback.perform()
                    settings.customThemeColorHex = ""
                    settings.customThemeColorEnabled = false
                }
                .disabled(!isCustom)
            }
        }
        .padding(.vertical, 2)
    }
}

#if os(iOS)
/// iOS 16 上二级设置页在 push 转场期间使用透明 `scrollEdgeAppearance`，若列表已恢复
/// 滚动偏移，首行内容会直接透出并与导航栏标题重叠，动画结束时再突现白底造成顶部闪烁。
private struct IOS16SettingsSubpageNavBarModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #unavailable(iOS 17.0) {
            content.toolbarBackground(.visible, for: .navigationBar)
        } else {
            content
        }
    }
}

/// Form 在 iOS 16 起由列表承载；首行离屏后仍由设置页持有观察者。
@MainActor
private final class SettingsScrollMemory: ObservableObject {
    private weak var list: UIScrollView?
    private var observation: NSKeyValueObservation?
    private var savedY: Binding<Double>?

    var isAttached: Bool { list?.window != nil }

    func attach(_ scroll: UIScrollView, offset: Binding<Double>, restoreOffset: Bool) {
        guard list !== scroll else { return }
        list = scroll
        savedY = offset
        observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] view, _ in
            MainActor.assumeIsolated {
                guard let self, view.isDragging || view.isDecelerating else { return }
                self.savedY?.wrappedValue = Double(max(0, view.contentOffset.y + view.adjustedContentInset.top))
            }
        }
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let list = scroll, self.list === list else { return }
            self.restoreIfReady(list, offset: offset, restoreOffset: restoreOffset, retriesLeft: 3)
        }
    }

    private func restoreIfReady(_ list: UIScrollView, offset: Binding<Double>, restoreOffset: Bool, retriesLeft: Int) {
        guard self.list === list, list.window != nil, !list.isTracking, !list.isDragging, !list.isDecelerating else { return }
        list.layoutIfNeeded()
        if !restoreOffset {
            offset.wrappedValue = Double(max(0, list.contentOffset.y + list.adjustedContentInset.top))
            return
        }
        let y = offset.wrappedValue
        // 原本就在顶部时不再写 contentOffset，避免干扰 iOS 16 大标题展开或触发顶栏跳闪。
        guard y > 0.5 else { return }
        let top = list.adjustedContentInset.top
        // push 初期 adjustedContentInset.top 可能尚未就位；此时写入偏移会把内容拉进导航栏后方。
        if (top <= 0 || list.contentSize.height <= 0) && retriesLeft > 0 {
            DispatchQueue.main.async { [weak self, weak list] in
                guard let self, let list else { return }
                self.restoreIfReady(list, offset: offset, restoreOffset: restoreOffset, retriesLeft: retriesLeft - 1)
            }
            return
        }
        let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        let targetY = max(-top, min(CGFloat(y) - top, max(-top, bottom)))
        if abs(list.contentOffset.y - targetY) > 0.5 {
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: targetY), animated: false)
        }
    }
}

// Keep scroll writes local so a drag does not invalidate the entire settings form.
private struct SettingsScrollPosition: View {
    @StateObject private var memory = SettingsScrollMemory()
    let restoreOffset: Bool
    @SceneStorage private var scrollY: Double

    init(key: String, restoreOffset: Bool = true) {
        self.restoreOffset = restoreOffset
        _scrollY = SceneStorage(wrappedValue: 0.0, key)
    }

    var body: some View {
        SettingsFormMarker(memory: memory, offset: $scrollY, restoreOffset: restoreOffset)
            .allowsHitTesting(false)
    }
}

private struct SettingsFormMarker: UIViewRepresentable {
    let memory: SettingsScrollMemory
    @Binding var offset: Double
    let restoreOffset: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard !memory.isAttached else { return }
        DispatchQueue.main.async { [weak view] in
            guard let view, !memory.isAttached else { return }
            var child = view
            while let parent = child.superview, !(parent is UIWindow) {
                if let scroll = parent as? UIScrollView {
                    memory.attach(scroll, offset: $offset, restoreOffset: restoreOffset)
                    return
                }
                // Form 背景和列表可能分属两个包装视图，只查当前页面中覆盖标记中心的分支。
                for sibling in parent.subviews where sibling !== child {
                    if let list = formList(in: sibling, behind: view) {
                        memory.attach(list, offset: $offset, restoreOffset: restoreOffset)
                        return
                    }
                }
                if parent.next is UIViewController { return }
                child = parent
            }
        }
    }

    private func formList(in candidate: UIView, behind marker: UIView) -> UIScrollView? {
        guard !candidate.isHidden, marker.bounds.width > 0 else { return nil }
        let rect = marker.convert(marker.bounds, to: candidate)
        guard candidate.bounds.contains(CGPoint(x: rect.midX, y: rect.midY)),
              candidate.bounds.width >= rect.width - 1 else { return nil }
        if let scroll = candidate as? UIScrollView, scroll.isScrollEnabled {
            return scroll
        }
        for child in candidate.subviews {
            if let list = formList(in: child, behind: marker) { return list }
        }
        return nil
    }
}

/// 隔离 `@AppStorage(CustomGlassStrength.key)` 的监听范围，避免拖动时触发整个设置页 `Form` 重建；
/// iOS 16 下进一步改用原生 `UISlider`，解决 `Form` cell 刷新打断 SwiftUI `Slider` 拖动手势的问题。
private struct CustomGlassStrengthRow: View {
    @AppStorage(CustomGlassStrength.key) private var customGlassStrength = CustomGlassStrength.original
    @State private var ios16Draft: Double = CustomGlassStrength.original

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("磨砂强度")
                Spacer()
                if #unavailable(iOS 17.0) {
                    Text(ios16Draft, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else {
                    Text(customGlassStrength, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            if #unavailable(iOS 17.0) {
                IOS16NativeSlider(
                    value: ios16Draft,
                    onChanged: { next in
                        ios16Draft = next
                        customGlassStrength = next
                    },
                    onEnded: { final in
                        ios16Draft = final
                        customGlassStrength = final
                    }
                )
                .frame(height: 32)
                .accessibilityLabel("磨砂强度")
                .accessibilityIdentifier("customGlassStrengthSlider")
                .onAppear { ios16Draft = customGlassStrength }
                .onChange(of: customGlassStrength) { updated in
                    if abs(ios16Draft - updated) > 0.001 {
                        ios16Draft = updated
                    }
                }
            } else {
                Slider(value: $customGlassStrength, in: 0...1) {
                    Text("磨砂强度")
                }
                .accessibilityIdentifier("customGlassStrengthSlider")
            }
            HStack {
                Text("全透明")
                Spacer()
                Text("完全不透明")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct IOS16NativeSlider: UIViewRepresentable {
    let value: Double
    let onChanged: (Double) -> Void
    let onEnded: (Double) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChanged: onChanged, onEnded: onEnded)
    }

    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.isContinuous = true
        slider.value = Float(min(1, max(0, value)))
        slider.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.editingEnded(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }

    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        // 拖动期间绝不回写 slider.value，避免 SwiftUI 刷新打断或拉回滑块。
        guard !slider.isTracking else { return }
        let target = Float(min(1, max(0, value)))
        if abs(slider.value - target) > 0.001 {
            slider.value = target
        }
    }

    final class Coordinator: NSObject {
        var onChanged: (Double) -> Void
        var onEnded: (Double) -> Void
        private var lastCommitAt: TimeInterval = 0

        init(onChanged: @escaping (Double) -> Void, onEnded: @escaping (Double) -> Void) {
            self.onChanged = onChanged
            self.onEnded = onEnded
        }

        @objc func valueChanged(_ sender: UISlider) {
            let now = CACurrentMediaTime()
            guard now - lastCommitAt >= 0.032 else { return }
            lastCommitAt = now
            onChanged(Double(sender.value))
        }

        @objc func editingEnded(_ sender: UISlider) {
            lastCommitAt = CACurrentMediaTime()
            onEnded(Double(sender.value))
        }
    }
}
#endif

private struct DurationReportHeaderRow: View {
    @Binding var isOn: Bool
    @State private var refreshing = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("听歌时长上报")
                Text("向所选平台同步听歌时长和最近播放。波点仅同步最近播放，Spotify 和 Apple Music 暂不支持官方上报。关闭后保留本地记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                guard !refreshing else { return }
                refreshing = true
                Task { @MainActor in
                    let res = await DurationReporter.shared.manualRefreshAndFlush()
                    refreshing = false
                    if res.uploadedSegments > 0 {
                        let mins = max(1, res.uploadedSeconds / 60)
                        if res.remainingSegments > 0 {
                            ToastCenter.shared.show("已补报 \(res.uploadedSegments) 条（约 \(mins) 分），尚有 \(res.remainingSegments) 条待补报")
                        } else {
                            ToastCenter.shared.show("已补报 \(res.uploadedSegments) 条记录（约 \(mins) 分）")
                        }
                    } else if res.remainingSegments > 0 {
                        ToastCenter.shared.show("仍有 \(res.remainingSegments) 条待补报，请检查网络或登录态")
                    } else {
                        ToastCenter.shared.show("已是最新，暂无待补报记录")
                    }
                }
            } label: {
                Group {
                    if refreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 30, height: 30)
                .background(.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!isOn || refreshing)
            .opacity(isOn ? 1 : 0.4)
            .accessibilityLabel("手动刷新并补报听歌时长")

            Toggle("", isOn: $isOn)
                .labelsHidden()
        }
    }
}

private struct DurationReportPlatformRow: View {
    let title: LocalizedStringKey
    let platform: DurationReporter.Platform
    @Binding var isOn: Bool
    @State private var summary: String = ""

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 8) {
                Text(title)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: DurationReporter.statsDidChangeNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        summary = DurationReporter.shared.reportedTimeSummary(for: platform)
    }
}
