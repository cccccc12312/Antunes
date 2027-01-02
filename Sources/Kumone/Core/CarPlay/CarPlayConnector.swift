// CarPlayConnector.swift — CarPlay lifecycle + template assembly + tap bridging.
// The single public type in KumoneCore, forwarded to by the app target's CarPlaySceneDelegate.

#if os(iOS)
import CarPlay
import Combine
import SwiftUI
import UIKit

/// The scene declaration survives re-signing even when the audio capability does not.
/// A successful scene connection also confirms access on systems without a task query.
@MainActor
public final class CarPlayAccess: ObservableObject {
    public static let shared = CarPlayAccess()
    enum State: Equatable { case missingScene, unauthorized, unknown, available }
    @Published private(set) var state: State = .unknown

    private init() {}

    public func configure(audioEntitlement: Bool?) {
        let manifest = Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any]
        let configurations = manifest?["UISceneConfigurations"] as? [String: Any]
        let scenes = configurations?["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: Any]]
        let registered = scenes?.contains { scene in
            guard scene["UISceneClassName"] as? String == "CPTemplateApplicationScene",
                  let name = scene["UISceneDelegateClassName"] as? String else { return false }
            return NSClassFromString(name) != nil
        } ?? false
        state = Self.resolve(hasScene: registered, entitlement: audioEntitlement)
    }

    static func resolve(hasScene: Bool, entitlement: Bool?) -> State {
        guard hasScene else { return .missingScene }
        guard let entitlement else { return .unknown }
        return entitlement ? .available : .unauthorized
    }

    fileprivate func confirmConnection() {
        if state != .available { state = .available }
    }
}

/// Owns the CarPlay connection lifecycle, the template hierarchy, and data loading.
/// It's a singleton — activated when a CarPlay scene connects, cleaned up when it disconnects.
@MainActor
public final class CarPlayConnector: NSObject {

    public static let shared = CarPlayConnector()

    // MARK: - State

    private weak var carWindow: UIWindow?
    private var nowPlayingOverlayHost: UIHostingController<CarPlayNowPlayingView>?
    private weak var connectedController: CPInterfaceController?
    private weak var interfaceController: CPInterfaceController?
    private var tabBar: CPTabBarTemplate?
    private var recommendTab: CPListTemplate?
    private var curatedTab: CPListTemplate?
    private var fmTab: CPListTemplate?
    private var libraryTab: CPListTemplate?
    private weak var playbackQueueTemplate: CPListTemplate?

    private var content = CarPlayContentStore()
    private var cancellables: Set<AnyCancellable> = []
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var recommendPlatform: MusicPlatform?
    private var curatedPlatform: MusicPlatform?
    private var recommendLoadTask: Task<Void, Never>?
    private var curatedLoadTask: Task<Void, Never>?

    // MARK: - Now Playing buttons
    private var controlsInstalled = false

    override init() {
        super.init()
    }

    // MARK: - Lifecycle

    /// Called when the CarPlay scene connects. Builds the root template and kicks off data loading.
    public func didConnect(interfaceController: CPInterfaceController, window: UIWindow? = nil) {
        carWindow = window
        CarPlayAccess.shared.confirmConnection()
        connectedController = interfaceController
        applyPreference(UserDefaults.standard.bool(forKey: "carPlayEnabled"))
    }

    func playbackTargetChanged() {
        guard interfaceController != nil else { return }
        refreshNowPlayingButtons()
        updateQueue()
        updateFMTab()
    }

    /// 车机场景回到前台或重新激活（例如刚在别的音乐 App 播放完再切回本 App）：
    /// 清理可能残留的自定义叠加层，刷新控制按钮，并兜底恢复根模板，避免黑屏/灰屏。
    public func sceneWillEnterForeground() {
        guard let controller = interfaceController else { return }
        dismissCustomNowPlayingOverlay()
        if controller.rootTemplate == nil, let tabBar {
            controller.setRootTemplate(tabBar, animated: false, completion: nil)
        }
        refreshNowPlayingButtons()
    }

    public func sceneDidBecomeActive() {
        guard let controller = interfaceController else { return }
        if controller.rootTemplate == nil, let tabBar {
            controller.setRootTemplate(tabBar, animated: false, completion: nil)
        }
        refreshNowPlayingButtons()
        updateQueue()
        updateFMTab()
    }

    public func sceneDidEnterBackground() {
        dismissCustomNowPlayingOverlay()
    }

    func applyPreference(_ enabled: Bool) {
        guard let controller = connectedController else { return }
        if interfaceController != nil { clearSession() }
        guard enabled else {
            let disabled = CPListTemplate(title: "AnTunes", sections: [])
            disabled.emptyViewTitleVariants = ["CarPlay 已关闭"]
            disabled.emptyViewSubtitleVariants = ["请在手机的设置 → 播放器中开启"]
            controller.setRootTemplate(disabled, animated: false, completion: nil)
            return
        }
        activate(controller)
    }

    private func activate(_ interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        NowPlayingManager.shared.setCarLyricsWindow(carWindow, active: true)
        content = CarPlayContentStore()
        cancellables.removeAll()

        // Force PlayerService to initialize (sets up the audio session and remote commands).
        _ = PlayerService.shared

        // 账号/平台切换（合并网易云、QQ、汽水、酷狗、波点并防抖），原地刷新四个标签页，
        // 避免频繁 setRootTemplate 导致 CarPlay 模板树失活黑屏。
        let qq = QQMusicAuth.shared
        let extra = ExtraPlatformAuthStore.shared
        Publishers.MergeMany([
            AccountStore.shared.$profile
                .removeDuplicates(by: { $0?.userId == $1?.userId })
                .dropFirst()
                .map { _ in () }
                .eraseToAnyPublisher(),
            qq.$uin.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            extra.$activePlatform.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            extra.$activeAccountID.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
        ])
        .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.rebuildAllTabs()
        }
        .store(in: &cancellables)

        // userPlaylists changes → only refresh the Library tab. (Also fires on logout when the list gets emptied.)
        AccountStore.shared.$userPlaylists
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.refreshLibraryTab()
            }
            .store(in: &cancellables)

        Publishers.MergeMany([
            LocalPlaylistStore.shared.$allPlaylists.map { _ in () }.eraseToAnyPublisher(),
            DownloadManager.shared.$offlineTracks.map { _ in () }.eraseToAnyPublisher(),
            qq.$createdPlaylists.map { _ in () }.eraseToAnyPublisher(),
            qq.$collectedPlaylists.map { _ in () }.eraseToAnyPublisher(),
            qq.$likedPlaylist.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.updateLibraryTab() }
        .store(in: &cancellables)

        // @Published 在赋值前发出通知，回到主队列后再读取最新图标状态。
        let player = PlayerService.shared
        Publishers.MergeMany([
            player.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            player.$shuffleEnabled.map { _ in () }.eraseToAnyPublisher(),
            player.$repeatMode.map { _ in () }.eraseToAnyPublisher(),
            player.$isFMMode.map { _ in () }.eraseToAnyPublisher(),
            player.$styleRadio.map { _ in () }.eraseToAnyPublisher(),
            AccountStore.shared.$likedTrackIDs.map { _ in () }.eraseToAnyPublisher(),
            AccountStore.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            qq.$likedTrackIDs.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.refreshNowPlayingButtons() }
        .store(in: &cancellables)

        player.$isFMMode.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateFMTab() }
            .store(in: &cancellables)

        // Subscribe to isPlaying in addition to isFMMode: the action button label
        // ("Next" vs "Resume Roaming") and the "Now Roaming" row both need to react
        // when playback starts or stops. Watching only isFMMode is what caused the
        // original sync bug — the button would stay stuck on "Start Roaming" forever
        // even after FM was actually playing, because isFMMode flips to true
        // synchronously inside startFM(), well before fmAdvance() has finished
        // fetching tracks and startPlaying() has flipped isPlaying to true.
        // Without this observer there's no later trigger to refresh the tab.
        PlayerService.shared.$isPlaying
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.updateFMTab()
            }
            .store(in: &cancellables)

        Publishers.MergeMany([
            player.$queue.map { _ in () }.eraseToAnyPublisher(),
            player.$shuffledQueue.map { _ in () }.eraseToAnyPublisher(),
            player.$playNextList.map { _ in () }.eraseToAnyPublisher(),
            player.$currentTrack.map { _ in () }.eraseToAnyPublisher(),
            player.$currentIndex.map { _ in () }.eraseToAnyPublisher(),
            player.$shuffleEnabled.map { _ in () }.eraseToAnyPublisher(),
            player.$fmUpcoming.map { _ in () }.eraseToAnyPublisher(),
            player.$isFMMode.map { _ in () }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.updateQueue() }
        .store(in: &cancellables)

        DownloadManager.shared.$network.map(\.connected).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                if connected { self?.scheduleFullReload(bootstrapIfNeeded: true) }
            }
            .store(in: &cancellables)

        // Configure the Now Playing buttons (persistent — live for the singleton's lifetime).
        configureNowPlayingButtons()

        // Build and install the root template.
        let root = makeRootTemplate()
        tabBar = root
        interfaceController.setRootTemplate(root, animated: true, completion: nil)
        updateLibraryTab()
        updateFMTab()

        // On cold start, finish account bootstrap first, then load all four tabs in their final logged-in/out state.
        scheduleFullReload(bootstrapIfNeeded: true)
    }

    /// Called when the CarPlay scene disconnects. Clears template references but doesn't stop playback.
    public func didDisconnect(interfaceController: CPInterfaceController) {
        guard connectedController === interfaceController else { return }
        connectedController = nil
        carWindow = nil
        clearSession()
    }

    private func clearSession() {
        dismissCustomNowPlayingOverlay()
        NowPlayingManager.shared.setCarLyricsWindow(nil, active: false)
        if controlsInstalled {
            let now = CPNowPlayingTemplate.shared
            now.remove(self)
            now.isUpNextButtonEnabled = false
            now.isAlbumArtistButtonEnabled = false
            now.updateNowPlayingButtons([])
            controlsInstalled = false
        }
        cancellables.removeAll()
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        recommendLoadTask?.cancel()
        recommendLoadTask = nil
        curatedLoadTask?.cancel()
        curatedLoadTask = nil
        recommendPlatform = nil
        curatedPlatform = nil
        interfaceController = nil
        content = CarPlayContentStore()
        tabBar = nil
        recommendTab = nil
        curatedTab = nil
        fmTab = nil
        libraryTab = nil
        playbackQueueTemplate = nil
    }

    // MARK: - Root template

    /// Builds the CPTabBarTemplate (Recommend / Curated / Roaming / Library) — mirrors the App's IOSTab layout 1:1.
    private func makeRootTemplate() -> CPTabBarTemplate {
        let recommend = CPListTemplate(title: String(localized: "推荐", bundle: AppLanguage.bundle), sections: [])
        recommend.tabImage = UIImage(systemName: "house")
        recommend.emptyViewTitleVariants = [String(localized: "正在加载推荐…", bundle: AppLanguage.bundle)]

        let curated = CPListTemplate(title: String(localized: "精选", bundle: AppLanguage.bundle), sections: [])
        curated.tabImage = UIImage(systemName: "square.grid.2x2")
        curated.emptyViewTitleVariants = [String(localized: "正在加载精选…", bundle: AppLanguage.bundle)]

        let fm = CPListTemplate(title: String(localized: "漫游", bundle: AppLanguage.bundle), sections: [])
        fm.tabImage = UIImage(systemName: "dot.radiowaves.left.and.right")
        fm.emptyViewTitleVariants = [String(localized: "请先登录账号", bundle: AppLanguage.bundle)]

        let library = CPListTemplate(title: String(localized: "我的", bundle: AppLanguage.bundle), sections: [])
        library.tabImage = UIImage(systemName: "person.crop.circle")
        library.emptyViewTitleVariants = [String(localized: "请先登录账号", bundle: AppLanguage.bundle)]

        self.recommendTab = recommend
        self.curatedTab = curated
        self.fmTab = fm
        self.libraryTab = library
        updatePlatformSwitchButtons()

        // CPNowPlayingTemplate is auto-presented by CarPlay whenever audio plays; it can't be added as a CPTabBarTemplate tab.
        return CPTabBarTemplate(templates: [recommend, curated, fm, library])
    }

    // MARK: - Platform switcher (Recommend & Curated)

    private func discoveryPlatforms() -> [MusicPlatform] {
        let configured = HomeFeedBlock.currentEnabledPlatforms(active: AccountStore.shared.activePlatform)
        if configured.count > 1 { return configured }
        // 若用户未勾选多平台推荐，仍保留全部 5 个平台便于车机随时切换（当前平台排在首位）。
        var all = MusicPlatform.allCases
        let active = AccountStore.shared.activePlatform
        if let idx = all.firstIndex(of: active) {
            all.remove(at: idx)
            all.insert(active, at: 0)
        }
        return all
    }

    private var activeRecommendPlatform: MusicPlatform {
        let list = discoveryPlatforms()
        if let chosen = recommendPlatform, list.contains(chosen) { return chosen }
        return AccountStore.shared.activePlatform
    }

    private var activeCuratedPlatform: MusicPlatform {
        let list = discoveryPlatforms()
        if let chosen = curatedPlatform, list.contains(chosen) { return chosen }
        return AccountStore.shared.activePlatform
    }

    private func updatePlatformSwitchButtons() {
        let recPlatform = activeRecommendPlatform
        recommendTab?.trailingNavigationBarButtons = [
            CPBarButton(title: recPlatform.shortBadge) { [weak self] _ in
                self?.pushPlatformPicker(forRecommend: true)
            }
        ]
        let curPlatform = activeCuratedPlatform
        curatedTab?.trailingNavigationBarButtons = [
            CPBarButton(title: curPlatform.shortBadge) { [weak self] _ in
                self?.pushPlatformPicker(forRecommend: false)
            }
        ]
    }

    private func pushPlatformPicker(forRecommend: Bool) {
        guard let controller = interfaceController else { return }
        let current = forRecommend ? activeRecommendPlatform : activeCuratedPlatform
        let items = discoveryPlatforms().map { platform -> CPListItem in
            let item = CPListItem(text: platform.displayName, detailText: platform == current ? "当前平台" : nil)
            item.handler = { [weak self] _, completion in
                guard let self else { completion(); return }
                if forRecommend {
                    self.recommendPlatform = platform
                    self.updatePlatformSwitchButtons()
                    self.loadRecommendTab(for: platform)
                } else {
                    self.curatedPlatform = platform
                    self.updatePlatformSwitchButtons()
                    self.loadCuratedTab(for: platform)
                }
                self.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        let title = forRecommend ? "推荐 · 切换平台" : "精选 · 切换平台"
        controller.pushTemplate(CPListTemplate(title: title, sections: [CPListSection(items: items)]), animated: true, completion: nil)
    }

    private func loadRecommendTab(for platform: MusicPlatform) {
        recommendLoadTask?.cancel()
        recommendTab?.emptyViewTitleVariants = [String(localized: "正在加载推荐…", bundle: AppLanguage.bundle)]
        recommendTab?.updateSections([])
        let generation = loadGeneration
        recommendLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            switch platform {
            case .netease:
                let next = content.copyForReload()
                let loggedIn = AccountStore.shared.hasAuthCookie
                async let r: Void = next.fetchRecommendPlaylists(loggedIn: loggedIn)
                async let t: Void = next.fetchToplists()
                async let rd: Void = next.fetchRadarPlaylists(loggedIn: loggedIn)
                async let al: Void = next.fetchNewAlbums()
                async let ar: Void = next.fetchTopArtists()
                _ = await (r, t, rd, al, ar)
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .netease else { return }
                content = next
                updateRecommendTab()

            case .qq:
                let qq = QQMusicAuth.shared
                if let cached = qq.cachedHomeData(), !cached.playlists.isEmpty {
                    updateQQRecommend(playlists: cached.playlists)
                }
                let home = await qq.fetchHomeData()
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .qq else { return }
                updateQQRecommend(playlists: home.playlists)

            case .qishui:
                // 先展示本地预设听歌模式，避免网络返回前白等
                updateQishuiRecommend(scenes: QishuiListeningScene.preferences, toplists: [], radios: [])
                let result = await ProviderPlatformOverride.runHome(as: .qishui) {
                    async let scenes = try? ExtraPlatformRouter.shared.qishuiListeningScenes()
                    async let charts = try? ExtraPlatformRouter.shared.toplists()
                    async let radios = try? ExtraPlatformRouter.shared.qishuiDiscoveryRadios()
                    return await (scenes ?? [], charts ?? [], radios ?? [])
                }
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .qishui else { return }
                let scenes = result.0.isEmpty ? QishuiListeningScene.preferences : result.0
                updateQishuiRecommend(scenes: scenes, toplists: result.1, radios: result.2)

            case .kugou:
                let data = try? await ProviderPlatformOverride.runHome(as: .kugou) {
                    try await ExtraPlatformRouter.shared.kugouHomeDiscovery()
                }
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .kugou else { return }
                updateKugouRecommend(data)

            case .bodian:
                let data = try? await ProviderPlatformOverride.runHome(as: .bodian) {
                    try await ExtraPlatformRouter.shared.bodianHomeDiscovery()
                }
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .bodian else { return }
                updateBodianRecommend(data)

            case .spotify:
                let data = try? await ProviderPlatformOverride.runHome(as: .spotify) {
                    try await ExtraPlatformRouter.shared.spotifyHomeDiscovery()
                }
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .spotify else { return }
                updateExtraCurated(playlists: (data?.madeForYou ?? []) + (data?.playlists ?? []), toplists: [], platform: .spotify)

            case .appleMusic:
                let data = try? await ProviderPlatformOverride.runHome(as: .appleMusic) {
                    try await ExtraPlatformRouter.shared.appleMusicHomeDiscovery()
                }
                guard !Task.isCancelled, generation == loadGeneration, activeRecommendPlatform == .appleMusic else { return }
                updateExtraCurated(playlists: (data?.sections.flatMap(\.playlists) ?? []) + (data?.playlists ?? []), toplists: [], platform: .appleMusic)
            }
        }
    }

    private func loadCuratedTab(for platform: MusicPlatform) {
        curatedLoadTask?.cancel()
        curatedTab?.emptyViewTitleVariants = [String(localized: "正在加载精选…", bundle: AppLanguage.bundle)]
        curatedTab?.updateSections([])
        let generation = loadGeneration
        curatedLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            switch platform {
            case .netease:
                let next = content.copyForReload()
                async let c: Void = next.fetchCuratedPlaylists()
                async let o: Void = next.fetchOfficialPlaylists()
                async let ch: Void = next.fetchChinesePlaylists()
                async let t: Void = next.fetchToplists()
                _ = await (c, o, ch, t)
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .netease else { return }
                content = next
                updateCuratedTab()

            case .qq:
                let qq = QQMusicAuth.shared
                if let cached = qq.cachedHomeData(), !cached.charts.isEmpty {
                    updateQQCurated(charts: cached.charts)
                }
                let home = await qq.fetchHomeData()
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .qq else { return }
                updateQQCurated(charts: home.charts)

            case .qishui:
                let result = await ProviderPlatformOverride.runHome(as: .qishui) {
                    async let playlists = try? ExtraPlatformRouter.shared.qishuiDiscoveryPlaylists(excluding: [])
                    async let charts = try? ExtraPlatformRouter.shared.toplists()
                    return await (playlists?.playlists ?? [], charts ?? [])
                }
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .qishui else { return }
                updateExtraCurated(playlists: result.0, toplists: result.1, platform: .qishui)

            case .kugou:
                let result = await ProviderPlatformOverride.runHome(as: .kugou) {
                    async let playlists = try? ExtraPlatformRouter.shared.kugouExplorePlaylists(sort: .recommended)
                    async let charts = try? ExtraPlatformRouter.shared.toplists()
                    return await (playlists ?? [], charts ?? [])
                }
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .kugou else { return }
                updateExtraCurated(playlists: result.0, toplists: result.1, platform: .kugou)

            case .bodian:
                let result = await ProviderPlatformOverride.runHome(as: .bodian) {
                    async let playlists = try? ExtraPlatformRouter.shared.bodianExplorePlaylists(category: "推荐")
                    async let charts = try? ExtraPlatformRouter.shared.toplists()
                    return await (playlists?.playlists ?? [], charts ?? [])
                }
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .bodian else { return }
                updateExtraCurated(playlists: result.0, toplists: result.1, platform: .bodian)

            case .spotify:
                let playlists = await ProviderPlatformOverride.runHome(as: .spotify) {
                    (try? await ExtraPlatformRouter.shared.recommendedPlaylists(for: .spotify, limit: 30)) ?? []
                }
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .spotify else { return }
                updateExtraCurated(playlists: playlists, toplists: [], platform: .spotify)

            case .appleMusic:
                let playlists = await ProviderPlatformOverride.runHome(as: .appleMusic) {
                    (try? await ExtraPlatformRouter.shared.recommendedPlaylists(for: .appleMusic, limit: 30)) ?? []
                }
                guard !Task.isCancelled, generation == loadGeneration, activeCuratedPlatform == .appleMusic else { return }
                updateExtraCurated(playlists: playlists, toplists: [], platform: .appleMusic)
            }
        }
    }

    private func updateQishuiRecommend(scenes: [QishuiListeningScene], toplists: [ToplistItem], radios: [PlaylistSummary]) {
        guard let recommendTab else { return }
        var sections: [CPListSection] = []
        if !scenes.isEmpty {
            let modeItems = scenes.prefix(40).map { scene -> CPListItem in
                let item = CPListItem(text: scene.title, detailText: nil)
                item.accessoryType = .none
                item.setImage(UIImage(systemName: "waveform.circle.fill"))
                item.handler = { _, completion in
                    PlayerService.shared.startFM(platform: .qishui, scene: scene)
                    completion()
                }
                return item
            }
            sections.append(CPListSection(items: modeItems, header: String(localized: "听歌模式", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        if !toplists.isEmpty {
            let chartItems = toplists.prefix(20).map { chart -> CPListItem in
                let item = CPListItem(text: chart.name, detailText: chart.updateFrequency)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushExtraPlaylist(id: chart.id, title: chart.name, platform: .qishui)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: chart.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: chartItems, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        if !radios.isEmpty {
            let radioItems = radios.prefix(20).map { radio -> CPListItem in
                let item = CPListItem(text: radio.name, detailText: nil)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushExtraPlaylist(id: radio.id, title: radio.name, platform: .qishui)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: radio.coverURL)
                return item
            }
            sections.append(CPListSection(items: radioItems, header: String(localized: "推荐电台", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        recommendTab.emptyViewTitleVariants = [String(localized: "暂无推荐", bundle: AppLanguage.bundle)]
        recommendTab.updateSections(sections)
    }

    private func updateKugouRecommend(_ data: ExtraPlatformRouter.KugouHomeData?) {
        guard let recommendTab else { return }
        var sections: [CPListSection] = []
        if let data {
            if !data.playlists.isEmpty {
                let items = data.playlists.prefix(24).map { pl -> CPListItem in
                    let item = CPListItem(text: pl.name, detailText: nil)
                    item.handler = { [weak self] _, done in
                        self?.pushExtraPlaylist(id: pl.id, title: pl.name, platform: .kugou)
                        done()
                    }
                    CarPlayTemplateFactory.fillArtwork(item, from: pl.coverURL)
                    return item
                }
                sections.append(CPListSection(items: items, header: String(localized: "推荐歌单", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
            }
            if !data.toplists.isEmpty {
                let items = data.toplists.prefix(15).map { chart -> CPListItem in
                    let item = CPListItem(text: chart.name, detailText: chart.updateFrequency)
                    item.handler = { [weak self] _, done in
                        self?.pushExtraPlaylist(id: chart.id, title: chart.name, platform: .kugou)
                        done()
                    }
                    CarPlayTemplateFactory.fillArtwork(item, from: chart.coverImgUrl)
                    return item
                }
                sections.append(CPListSection(items: items, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
            }
        }
        recommendTab.emptyViewTitleVariants = [String(localized: "暂无推荐", bundle: AppLanguage.bundle)]
        recommendTab.updateSections(sections)
    }

    private func updateBodianRecommend(_ data: ExtraPlatformRouter.BodianHomeData?) {
        guard let recommendTab else { return }
        var sections: [CPListSection] = []
        if let data {
            let lists = data.personalPlaylists + data.treasurePlaylists + data.themePlaylists
            if !lists.isEmpty {
                let items = lists.prefix(24).map { pl -> CPListItem in
                    let item = CPListItem(text: pl.name, detailText: nil)
                    item.handler = { [weak self] _, done in
                        self?.pushExtraPlaylist(id: pl.id, title: pl.name, platform: .bodian)
                        done()
                    }
                    CarPlayTemplateFactory.fillArtwork(item, from: pl.coverURL)
                    return item
                }
                sections.append(CPListSection(items: items, header: String(localized: "推荐歌单", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
            }
            if !data.toplists.isEmpty {
                let items = data.toplists.prefix(15).map { chart -> CPListItem in
                    let item = CPListItem(text: chart.name, detailText: chart.updateFrequency)
                    item.handler = { [weak self] _, done in
                        self?.pushExtraPlaylist(id: chart.id, title: chart.name, platform: .bodian)
                        done()
                    }
                    CarPlayTemplateFactory.fillArtwork(item, from: chart.coverImgUrl)
                    return item
                }
                sections.append(CPListSection(items: items, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
            }
        }
        recommendTab.emptyViewTitleVariants = [String(localized: "暂无推荐", bundle: AppLanguage.bundle)]
        recommendTab.updateSections(sections)
    }

    private func updateExtraCurated(playlists: [PlaylistSummary], toplists: [ToplistItem], platform: MusicPlatform) {
        guard let curatedTab else { return }
        var sections: [CPListSection] = []
        if !playlists.isEmpty {
            let items = playlists.prefix(30).map { pl -> CPListItem in
                let item = CPListItem(text: pl.name, detailText: nil)
                item.handler = { [weak self] _, done in
                    self?.pushExtraPlaylist(id: pl.id, title: pl.name, platform: platform)
                    done()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: pl.coverURL)
                return item
            }
            sections.append(CPListSection(items: items, header: String(localized: "精选歌单", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        if !toplists.isEmpty {
            let items = toplists.prefix(20).map { chart -> CPListItem in
                let item = CPListItem(text: chart.name, detailText: chart.updateFrequency)
                item.handler = { [weak self] _, done in
                    self?.pushExtraPlaylist(id: chart.id, title: chart.name, platform: platform)
                    done()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: chart.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: items, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        curatedTab.emptyViewTitleVariants = [String(localized: "暂无精选歌单", bundle: AppLanguage.bundle)]
        curatedTab.updateSections(sections)
    }

    private func pushExtraPlaylist(id: Int, title: String, platform: MusicPlatform) {
        pushTracks(title: title, load: {
            try? await ProviderPlatformOverride.run(as: platform) {
                try await ExtraPlatformRouter.shared.playlistDetail(id: id, sourcePlatform: platform).playlist.tracks ?? []
            }
        }, context: .playlist(id: id, name: title))
    }

    // MARK: - Now Playing button configuration

    private func configureNowPlayingButtons() {
        let now = CPNowPlayingTemplate.shared
        now.isUpNextButtonEnabled = false
        now.isAlbumArtistButtonEnabled = true
        now.add(self)
        controlsInstalled = true
        refreshNowPlayingButtons()
    }

    private func refreshNowPlayingButtons() {
        guard controlsInstalled else { return }
        let player = PlayerService.shared
        let liked = player.currentTrack.map { AccountStore.shared.isLiked($0) } ?? false
        let favorite = CPNowPlayingImageButton(image: nowPlayingGlyph(liked ? "heart.fill" : "heart", active: liked)) { [weak self] _ in
            guard let track = PlayerService.shared.currentTrack else { return }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(track: track, chooseAccount: false)
                self?.refreshNowPlayingButtons()
            }
        }
        favorite.isEnabled = player.currentTrack != nil
        let symbol = player.shuffleEnabled ? "shuffle" : (player.repeatMode == .one ? "repeat.1" : "repeat")
        let mode = CPNowPlayingImageButton(image: nowPlayingGlyph(symbol, active: false)) { _ in
            PlayerService.shared.cyclePlaybackMode()
        }
        mode.isEnabled = !player.isFMMode && !player.isStyleRadioMode
        let queue = CPNowPlayingImageButton(image: nowPlayingGlyph("list.bullet", active: false)) { [weak self] _ in
            self?.showQueue()
        }
        let more = CPNowPlayingImageButton(image: nowPlayingGlyph("ellipsis", active: false)) { [weak self] _ in
            self?.showMoreActionsMenu()
        }
        more.isEnabled = player.currentTrack != nil
        let carLayout = CPNowPlayingImageButton(image: nowPlayingGlyph("rectangle.split.2x1", active: nowPlayingOverlayHost != nil)) { [weak self] _ in
            self?.toggleCustomNowPlayingOverlay()
        }
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([favorite, mode, queue, more, carLayout])
    }

    // MARK: - Custom CarPlay Split Now Playing Overlay

    private func toggleCustomNowPlayingOverlay() {
        if nowPlayingOverlayHost != nil {
            dismissCustomNowPlayingOverlay()
        } else {
            presentCustomNowPlayingOverlay()
        }
    }

    private func presentCustomNowPlayingOverlay() {
        guard let window = carWindow else { return }
        dismissCustomNowPlayingOverlay()
        let view = CarPlayNowPlayingView(
            onDismiss: { [weak self] in
                self?.dismissCustomNowPlayingOverlay()
            },
            onOpenQueue: { [weak self] in
                self?.dismissCustomNowPlayingOverlay()
                self?.showQueue()
            },
            onOpenMoreMenu: { [weak self] in
                self?.dismissCustomNowPlayingOverlay()
                self?.showMoreActionsMenu()
            }
        )
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        host.view.frame = window.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(host.view)
        window.bringSubviewToFront(host.view)
        nowPlayingOverlayHost = host
        refreshNowPlayingButtons()
    }

    private func dismissCustomNowPlayingOverlay() {
        nowPlayingOverlayHost?.view.removeFromSuperview()
        nowPlayingOverlayHost = nil
        refreshNowPlayingButtons()
    }

    /// 与移动端右上角操作列表一致的车机操作菜单：播放来源、歌词来源、播放模式、睡眠定时、DLNA、专辑/歌手。
    private func showMoreActionsMenu() {
        guard let controller = interfaceController, let track = PlayerService.shared.currentTrack else { return }
        let player = PlayerService.shared
        var sections: [CPListSection] = []

        // 1. 播放来源
        let sourceItem = CPListItem(text: "播放来源", detailText: PlaybackSources.shared.mode.title)
        sourceItem.handler = { [weak self] _, completion in
            self?.pushPlaybackSourcePicker()
            completion()
        }

        // 2. 歌词来源
        let lyricSourceItem = CPListItem(text: "歌词来源", detailText: player.lyricsSource(for: track).title)
        lyricSourceItem.handler = { [weak self] _, completion in
            self?.pushLyricsSourcePicker(track: track)
            completion()
        }

        // 3. 播放模式
        let modeText = player.repeatMode == .one ? "单曲循环" : (player.shuffleEnabled ? "随机播放" : "列表循环")
        let modeItem = CPListItem(text: "播放模式", detailText: modeText)
        modeItem.handler = { [weak self] _, completion in
            player.cyclePlaybackMode()
            self?.interfaceController?.popTemplate(animated: true, completion: nil)
            completion()
        }

        // 4. 睡眠定时
        let sleepDetail: String
        switch player.sleepTimer.state {
        case .inactive: sleepDetail = "未开启"
        case .countdown(let deadline): sleepDetail = "剩余 \(Formatters.duration(max(0, deadline.timeIntervalSinceNow)))"
        case .endOfCurrentTrack: sleepDetail = "本曲结束"
        }
        let sleepItem = CPListItem(text: "睡眠定时", detailText: sleepDetail)
        sleepItem.handler = { [weak self] _, completion in
            self?.pushSleepTimerPicker()
            completion()
        }

        // 5. DLNA
        let dlnaDetail = DLNACastService.shared.connectedDevice?.name ?? "本机输出"
        let dlnaItem = CPListItem(text: "DLNA", detailText: dlnaDetail)
        dlnaItem.handler = { [weak self] _, completion in
            self?.pushDLNAPicker()
            completion()
        }

        // 6. 专辑 / 歌手
        let albumItem = CPListItem(text: "查看专辑 / 歌手", detailText: track.album.name.isEmpty ? track.artistNames : track.album.name)
        albumItem.handler = { [weak self] _, completion in
            self?.showAlbumOrArtistOfCurrentTrack()
            completion()
        }

        sections.append(CPListSection(items: [sourceItem, lyricSourceItem, modeItem, sleepItem, dlnaItem, albumItem]))
        let menuTemplate = CPListTemplate(title: "更多操作", sections: sections)
        controller.pushTemplate(menuTemplate, animated: true, completion: nil)
    }

    private func pushPlaybackSourcePicker() {
        guard let controller = interfaceController else { return }
        let current = PlaybackSources.shared.mode
        let items = PlaybackSources.Mode.allCases.map { mode -> CPListItem in
            let item = CPListItem(text: mode.title, detailText: mode == current ? "当前使用" : nil)
            item.handler = { [weak self] _, completion in
                PlaybackSources.shared.setMode(mode)
                PlayerService.shared.reloadCurrentTrackForSourceChange()
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        controller.pushTemplate(CPListTemplate(title: "播放来源", sections: [CPListSection(items: items)]), animated: true, completion: nil)
    }

    private func pushLyricsSourcePicker(track: Track) {
        guard let controller = interfaceController else { return }
        let player = PlayerService.shared
        let active = player.lyricsSource(for: track)
        let items = player.availableLyricsSources(for: track).map { source -> CPListItem in
            let item = CPListItem(text: source.title, detailText: source == active ? "当前使用" : nil)
            item.handler = { [weak self] _, completion in
                player.selectLyricsSource(source, for: track)
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        controller.pushTemplate(CPListTemplate(title: "歌词来源", sections: [CPListSection(items: items)]), animated: true, completion: nil)
    }

    private func pushSleepTimerPicker() {
        guard let controller = interfaceController else { return }
        let timer = PlayerService.shared.sleepTimer
        var items: [CPListItem] = [15, 30, 45, 60, 90].map { minutes in
            let item = CPListItem(text: "\(minutes) 分钟", detailText: nil)
            item.handler = { [weak self] _, completion in
                timer.schedule(afterMinutes: minutes)
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        let endItem = CPListItem(text: "当前歌曲结束后停止", detailText: nil)
        endItem.handler = { [weak self] _, completion in
            timer.scheduleAtEndOfCurrentTrack()
            self?.interfaceController?.popTemplate(animated: true, completion: nil)
            completion()
        }
        items.append(endItem)
        if timer.state.isActive {
            let cancelItem = CPListItem(text: "取消睡眠定时", detailText: nil)
            cancelItem.handler = { [weak self] _, completion in
                timer.cancel()
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            items.append(cancelItem)
        }
        controller.pushTemplate(CPListTemplate(title: "睡眠定时", sections: [CPListSection(items: items)]), animated: true, completion: nil)
    }

    private func pushDLNAPicker() {
        guard let controller = interfaceController else { return }
        let dlna = DLNACastService.shared
        dlna.startScan()
        var items: [CPListItem] = []
        let localItem = CPListItem(text: "系统输出 / 本机", detailText: dlna.isCasting ? nil : "当前使用")
        localItem.handler = { [weak self] _, completion in
            dlna.disconnect()
            self?.interfaceController?.popTemplate(animated: true, completion: nil)
            completion()
        }
        items.append(localItem)
        for dev in dlna.devices {
            let connected = dlna.connectedDevice?.id == dev.id
            let item = CPListItem(text: dev.name, detailText: connected ? "已连接 · 再点切回本机" : dev.host)
            item.handler = { [weak self] _, completion in
                dlna.toggleDevice(dev)
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            items.append(item)
        }
        controller.pushTemplate(CPListTemplate(title: "DLNA 音频输出", sections: [CPListSection(items: items)]), animated: true, completion: nil)
    }

    private func nowPlayingGlyph(_ systemName: String, active: Bool) -> UIImage {
        let config = UIImage.SymbolConfiguration(pointSize: 26, weight: active ? .bold : .semibold, scale: .large)
        let tint: UIColor = active ? .systemRed : .white
        let traits = carWindow?.traitCollection
        let symbol = (traits.flatMap { UIImage(systemName: systemName, compatibleWith: $0)?.applyingSymbolConfiguration(config) }
            ?? UIImage(systemName: systemName, withConfiguration: config))?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
        guard let symbol else { return UIImage() }
        let canvas = CGSize(width: 28, height: 28)
        let format = UIGraphicsImageRendererFormat()
        format.scale = carWindow?.screen.scale ?? UIScreen.main.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        return renderer.image { _ in
            let ratio = min(canvas.width / max(1, symbol.size.width), canvas.height / max(1, symbol.size.height))
            let drawSize = CGSize(width: symbol.size.width * ratio, height: symbol.size.height * ratio)
            let origin = CGPoint(x: (canvas.width - drawSize.width) / 2, y: (canvas.height - drawSize.height) / 2)
            symbol.draw(in: CGRect(origin: origin, size: drawSize))
        }.withRenderingMode(.alwaysOriginal)
    }

    // MARK: - Now Playing navigation

    /// 当前曲目置顶，其后按实际播放顺序列出整圈，重复歌曲按原队列位置跳转。
    func queueSnapshot() -> CPListTemplate {
        let player = PlayerService.shared
        let scope = AccountStore.shared.offlineScope
        let entries = player.playbackList
        let remaining: [PlaybackQueuePlan.ListEntry]
        if let current = entries.firstIndex(where: { $0.isCurrent }) {
            remaining = Array(entries.dropFirst(current + 1)) + Array(entries.prefix(current))
        } else {
            remaining = entries
        }
        return CarPlayTemplateFactory.queueTemplate(
            current: player.currentTrack, upcoming: remaining.map { $0.track },
            onCurrentTap: { [weak self] in
                guard scope == AccountStore.shared.offlineScope else { return }
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
            },
            onTrackTap: { [weak self] index, track in
                guard scope == AccountStore.shared.offlineScope else { return }
                guard remaining.indices.contains(index), remaining[index].track.id == track.id else { return }
                player.jumpToPlaylistEntry(remaining[index])
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
            }
        )
    }

    private func showQueue() {
        guard let controller = interfaceController else { return }
        if let existing = playbackQueueTemplate, controller.topTemplate === existing { return }
        let template = queueSnapshot()
        playbackQueueTemplate = template
        controller.pushTemplate(template, animated: true, completion: nil)
    }

    private func updateQueue() {
        guard let template = playbackQueueTemplate else { return }
        template.updateSections(queueSnapshot().sections)
    }

    /// The list already contains the phone's track metadata. Playback resolves
    /// audio through its shared local-first player without loading the list again.
    static func playLoadedTracks(_ tracks: [Track], context: PlayContext, startAt: Track? = nil) {
        PlayerService.shared.play(tracks: tracks, source: context.source, startAt: startAt, context: context, preferCurrentOfficial: false)
    }

    /// Opens the current track's album, falling back to its first artist when the track carries no
    /// album (cloud-disk uploads and some FM tracks decode with `album.id == 0`).
    private func showAlbumOrArtistOfCurrentTrack() {
        guard let track = PlayerService.shared.currentTrack else { return }

        if track.album.id > 0 {
            pushTracks(
                title: track.album.name,
                context: .album(id: track.album.id, name: track.album.name)
            )
        } else if let artist = track.artists.first, artist.id > 0 {
            pushTracks(
                title: artist.name,
                context: .artist(id: artist.id, name: artist.name)
            )
        }
    }

    // MARK: - Data loading

    /// The Recommend tab's section order matches `HomeView.loadedBody` 1:1.
    private static let homeToplistWhitelist: Set<Int> = [
        19_723_756, 3_779_629, 2_884_035, 3_778_678, 60_198
    ]

    /// Loads all four tabs' data into an independent snapshot in parallel.
    /// The last three fetchers are guarded by `loggedIn` so logged-out callers don't hit a guaranteed 401.
    private func loadAllTabs(into content: CarPlayContentStore, loggedIn: Bool) async {
        if DownloadManager.shared.network.isKnown && !DownloadManager.shared.network.connected {
            await content.fetchDailyTracks(loggedIn: loggedIn)
            await content.fetchRecentsTracks(loggedIn: loggedIn)
            await content.fetchCloudTracks(loggedIn: loggedIn)
            return
        }
        async let r: Void = content.fetchRecommendPlaylists(loggedIn: loggedIn)
        async let c: Void = content.fetchCuratedPlaylists()
        async let o: Void = content.fetchOfficialPlaylists()
        async let ch: Void = content.fetchChinesePlaylists()
        async let t: Void = content.fetchToplists()
        async let d: Void = content.fetchDailyTracks(loggedIn: loggedIn)
        async let e: Void = content.fetchRecentsTracks(loggedIn: loggedIn)
        async let l: Void = content.fetchCloudTracks(loggedIn: loggedIn)
        async let rd: Void = content.fetchRadarPlaylists(loggedIn: loggedIn)
        async let al: Void = content.fetchNewAlbums()
        async let ar: Void = content.fetchTopArtists()

        _ = await (r, c, o, ch, t, d, e, l, rd, al, ar)
    }

    /// Only the latest batch of requests is allowed to commit, so cold-start or account-switch races can't let an older account's data clobber a newer one.
    private func scheduleFullReload(bootstrapIfNeeded: Bool) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await DownloadManager.shared.start()
            guard !Task.isCancelled, generation == loadGeneration, interfaceController != nil else { return }
            updateLibraryTab()
            updateFMTab()
            if bootstrapIfNeeded, !AccountStore.shared.isBootstrapped,
               !DownloadManager.shared.network.isKnown || DownloadManager.shared.network.connected {
                await AccountStore.shared.bootstrap()
            }
            guard !Task.isCancelled,
                  generation == loadGeneration,
                  interfaceController != nil else { return }

            let qq = QQMusicAuth.shared
            if AccountStore.shared.activePlatform == .qq {
                let uin = qq.uin
                if DownloadManager.shared.network.connected { await qq.refreshLibrary() }
                guard !Task.isCancelled, generation == loadGeneration, qq.uin == uin else { return }
                updateLibraryTab()
                updateFMTab()
            } else if AccountStore.shared.activePlatform == .netease {
                let nextContent = content.copyForReload()
                let loggedIn = AccountStore.shared.isLoggedIn
                await loadAllTabs(into: nextContent, loggedIn: loggedIn)
                guard !Task.isCancelled,
                      generation == loadGeneration,
                      interfaceController != nil else { return }
                content = nextContent
                updateFMTab()
                updateLibraryTab()
            } else {
                updateFMTab()
                updateLibraryTab()
            }
            updatePlatformSwitchButtons()
            loadRecommendTab(for: activeRecommendPlatform)
            loadCuratedTab(for: activeCuratedPlatform)
        }
    }

    /// Refreshes the Recommend tab's sections, matching `App HomeView.loadedBody` exactly:
    /// 1. Today's picks (feature cards: Daily / Personal FM / Heartbeat) — login-only
    /// 2. Recommended playlists
    /// 3. Radar playlists — login-only
    /// 4. Toplists (5 fixed IDs, same as the App)
    /// 5. New albums
    /// 6. Recommended artists
    private func updateRecommendTab() {
        guard let recommendTab else { return }
        var sections: [CPListSection] = []
        let loggedIn = AccountStore.shared.isLoggedIn

        // 1. Today's picks — feature cards
        if loggedIn {
            sections.append(contentsOf: CarPlayTemplateFactory.recommendFeatureSections(
                onTap: { [weak self] feature in self?.handleRecommendFeatureTap(feature) }
            ))
        }

        // 2. Recommended playlists
        sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
            content.recommendPlaylists,
            onPlaylistTap: { [weak self] playlist in
                self?.pushPlaylistDetail(playlist)
            }
        ))

        // 3. Radar playlists — login-only
        if loggedIn, !content.radarPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.radarPlaylistSections(
                content.radarPlaylists,
                onTap: { [weak self] radar in self?.pushRadarPlaylist(radar) }
            ))
        }

        // 4. Toplists (5 entries, filtered with the same whitelist App HomeView uses).
        let homeToplists = content.toplists.filter {
            Self.homeToplistWhitelist.contains($0.id)
        }
        if !homeToplists.isEmpty {
            let toplistItems = homeToplists.map { toplist -> CPListItem in
                let item = CPListItem(text: toplist.name, detailText: toplist.updateFrequency)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushToplistDetail(toplist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: toplist.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: toplistItems, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }

        // 5. New albums
        if !content.newAlbums.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.newAlbumSections(
                content.newAlbums,
                onTap: { [weak self] album in self?.pushAlbum(album) }
            ))
        }

        // 6. Recommended artists
        if !content.topArtists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.topArtistSections(
                content.topArtists,
                onTap: { [weak self] artist in self?.pushArtist(artist) }
            ))
        }

        recommendTab.updateSections(sections)
        if sections.isEmpty {
            recommendTab.emptyViewTitleVariants = [String(localized: "暂无推荐歌单", bundle: AppLanguage.bundle)]
        }
    }

    /// Tap handler for the Recommend tab's top feature rows:
    /// - Daily → push the tracks list (reuses the Library tab's .daily entry)
    /// - Personal FM → start FM
    /// - Heartbeat → use `likedSongsPlaylist` + `likedTrackIDs` to drive `intelligenceList` (same as HomeView)
    private func handleRecommendFeatureTap(_ feature: CarPlayRecommendFeature) {
        switch feature {
        case .daily:
            pushLibraryEntry(.daily, liked: nil)
        case .fm:
            PlayerService.shared.startFM()
        case .heartbeat:
            startHeartbeatMode()
        }
    }

    /// Heartbeat mode: pick one random liked track as a seed, then ask
    /// `intelligenceList` for a similar queue. Copied from `HomeView.startHeartbeatMode`
    /// so we don't have to expose HomeView to CarPlay.
    private func startHeartbeatMode() {
        let account = AccountStore.shared
        guard let likedList = account.likedSongsPlaylist else {
            ToastCenter.shared.show(String(localized: "未找到我喜欢的音乐", bundle: AppLanguage.bundle))
            return
        }
        let scope = account.offlineScope
        Task {
            guard let seed = account.likedTrackIDs.randomElement() else {
                ToastCenter.shared.show(String(localized: "先收藏一些喜欢的歌曲吧", bundle: AppLanguage.bundle))
                return
            }
            do {
                let tracks = try await MusicAPI.intelligenceList(songID: seed, playlistID: likedList.id)
                guard interfaceController != nil, scope == account.offlineScope else { return }
                guard !tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "心动模式暂时不可用", bundle: AppLanguage.bundle))
                    return
                }
                PlayerService.shared.play(
                    tracks: tracks,
                    source: .playlist(likedList.id),
                    context: .heartbeat,
                    preferCurrentOfficial: false
                )
                ToastCenter.shared.show(String(localized: "已开启心动模式", bundle: AppLanguage.bundle))
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// Refreshes the Curated tab's sections: high-quality + hot + toplists + official + Chinese playlists.
    /// Mirrors the category chips in App ExploreView (All / Featured / Toplists / Official / Chinese).
    private func updateCuratedTab() {
        guard let curatedTab else { return }
        var sections = CarPlayTemplateFactory.playlistSections(
            content.highQualityPlaylists,
            onPlaylistTap: { [weak self] playlist in
                self?.pushPlaylistDetail(playlist)
            }
        )
        if !content.hotPlaylists.isEmpty {
            let hotItems = content.hotPlaylists.map { playlist -> CPListItem in
                let item = CPListItem(text: playlist.name, detailText: nil)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushPlaylistDetail(playlist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: playlist.coverURL)
                return item
            }
            sections.append(CPListSection(items: hotItems, header: String(localized: "热门歌单", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        // Toplists get their own section below.
        if !content.toplists.isEmpty {
            let toplistItems = content.toplists.map { toplist -> CPListItem in
                let item = CPListItem(text: toplist.name, detailText: toplist.updateFrequency)
                item.accessoryType = .none
                item.handler = { [weak self] _, completion in
                    self?.pushToplistDetail(toplist)
                    completion()
                }
                CarPlayTemplateFactory.fillArtwork(item, from: toplist.coverImgUrl)
                return item
            }
            sections.append(CPListSection(items: toplistItems, header: String(localized: "排行榜", bundle: AppLanguage.bundle), sectionIndexTitle: nil))
        }
        // Official playlists — backs the "Official" chip in App ExploreView.
        if !content.officialPlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.officialPlaylists,
                onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) },
                header: String(localized: "官方歌单", bundle: AppLanguage.bundle)
            ))
        }
        // Chinese playlists — backs the "Chinese" chip in App ExploreView.
        if !content.chinesePlaylists.isEmpty {
            sections.append(contentsOf: CarPlayTemplateFactory.playlistSections(
                content.chinesePlaylists,
                onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) },
                header: String(localized: "华语歌单", bundle: AppLanguage.bundle)
            ))
        }
        curatedTab.updateSections(sections)
        if content.highQualityPlaylists.isEmpty, content.hotPlaylists.isEmpty, content.toplists.isEmpty,
           content.officialPlaylists.isEmpty, content.chinesePlaylists.isEmpty {
            curatedTab.emptyViewTitleVariants = [String(localized: "暂无精选歌单", bundle: AppLanguage.bundle)]
        }
    }

    /// Refreshes the Roaming tab on CarPlay. Logged-in users get the FM template
    /// with the currently playing track row plus the action button (Start Roaming /
    /// Next / Resume Roaming). Logged-out users see an empty view prompting them
    /// to sign in first.
    private func updateFMTab() {
        guard let fmTab else { return }
        let loggedIn = AccountStore.shared.isLoggedIn || QQMusicAuth.shared.isLoggedIn
        if !loggedIn {
            fmTab.updateSections([])
            fmTab.emptyViewTitleVariants = [String(localized: "请先登录账号", bundle: AppLanguage.bundle)]
            return
        }
        let player = PlayerService.shared
        let sections = CarPlayTemplateFactory.fmSection(
            isFMMode: player.isFMMode,
            isPlaying: player.isPlaying,
            currentTrack: player.currentTrack,
            onActionTap: { [weak self] in self?.handleFMTap() }
        )
        fmTab.updateSections(sections)
        fmTab.emptyViewTitleVariants = [String(localized: "正在加载…", bundle: AppLanguage.bundle)]
    }

    /// What happens when the driver taps the FM tab's action button, depending
    /// on what the player is doing right now:
    /// - FM mode is off entirely → fire `startFM()` to begin a fresh roaming
    ///   session (fetches recommendations from the service and starts playing).
    /// - FM mode is on and we're playing → skip ahead via `fmNext()`. We
    ///   intentionally don't reuse `next()` here because FM doesn't use the
    ///   normal queue — its tracks are pulled one batch at a time from
    ///   The service's recommendation API, and CPNowPlayingTemplate's built-in
    ///   "next" button doesn't know about that semantics. Putting the skip
    ///   right on the FM tab keeps the driver's intent obvious.
    /// - FM mode is on but we're paused → just resume with `togglePlayPause()`.
    ///   Using `startFM()` here would wipe the FM queue and start a brand-new
    ///   session, which is definitely not what the driver wants when they
    ///   just hit pause and are tapping to come back.
    private func handleFMTap() {
        let player = PlayerService.shared
        if !player.isFMMode {
            player.startFM()
        } else if player.isPlaying {
            player.fmNext()
        } else {
            player.togglePlayPause()
        }
    }

    private func updateQQRecommend(playlists: [QQMusicAuth.PlaylistSummary]) {
        let items = playlists.prefix(40).map { list in
            let item = CPListItem(text: list.name, detailText: nil)
            CarPlayTemplateFactory.fillArtwork(item, from: list.coverURL)
            item.handler = { [weak self] _, done in
                self?.pushTracks(title: list.name, load: {
                    try? await QQMusicAuth.shared.fetchPlaylistDetail(dissid: list.id, publicRead: true).tracks
                }, context: .playlist(id: 0, name: list.name))
                done()
            }
            return item
        }
        recommendTab?.emptyViewTitleVariants = ["暂无推荐"]
        recommendTab?.updateSections(items.isEmpty ? [] : [CPListSection(items: items)])
    }

    private func updateQQCurated(charts: [QQMusicAuth.PlaylistSummary]) {
        let items = charts.prefix(40).map { list in
            let item = CPListItem(text: list.name, detailText: nil)
            CarPlayTemplateFactory.fillArtwork(item, from: list.coverURL)
            item.handler = { [weak self] _, done in
                self?.pushTracks(title: list.name, load: {
                    try? await QQMusicAuth.shared.fetchToplistDetail(topId: list.id).tracks
                }, context: .playlist(id: 0, name: list.name))
                done()
            }
            return item
        }
        curatedTab?.emptyViewTitleVariants = ["暂无排行榜"]
        curatedTab?.updateSections(items.isEmpty ? [] : [CPListSection(items: items)])
    }

    /// Refreshes the Library tab: pulls `userPlaylists` from `AccountStore` and renders 3 sections.
    private func updateLibraryTab() {
        guard let libraryTab else { return }
        let account = AccountStore.shared
        var entries = [CPListItem]()
        func add(_ title: String, _ load: @escaping @MainActor () async -> [Track]) {
            let item = CPListItem(text: title, detailText: nil)
            item.handler = { [weak self] _, done in
                self?.pushTracks(title: title, load: { await load() }, context: .playlist(id: 0, name: title))
                done()
            }
            entries.append(item)
        }
        add("已下载") { DownloadManager.shared.downloadedSongs() }
        add("全平台收藏") { await AllPlatformLikedModel.shared.tracksForCarPlay() }
        let qq = QQMusicAuth.shared
        if account.activePlatform == .qq {
            add("每日推荐") { await qq.fetchDailyTracks() }
            add("最近播放") { await qq.fetchRecentPlays().map(\.song) }
            let lists = [qq.likedPlaylist].compactMap { $0 } + qq.createdPlaylists + qq.collectedPlaylists
            var seen = Set<String>()
            for list in lists.prefix(40) where seen.insert(list.id).inserted {
                add(list.name) { (try? await qq.fetchPlaylistTracks(dissid: list.id)) ?? [] }
            }
        }
        let local = LocalPlaylistStore.shared.playlists.prefix(40).map { playlist in
            let id = playlist.id, name = playlist.name
            let item = CPListItem(text: name, detailText: "\(playlist.entries.count) 首")
            item.handler = { [weak self] _, done in
                self?.pushTracks(title: name, load: {
                    guard let current = LocalPlaylistStore.shared.playlist(id: id) else { return [] }
                    for entry in current.entries { entry.hydratePlaybackMetadata() }
                    return current.entries.map(\.track)
                }, context: .playlist(id: 0, name: name))
                done()
            }
            return item
        }
        var sections = [CPListSection(items: entries)]
        if !local.isEmpty { sections.append(CPListSection(items: local, header: "本地聚合", sectionIndexTitle: nil)) }
        guard account.isLoggedIn && account.activePlatform != .qq else {
            libraryTab.updateSections(sections)
            return
        }
        let model = CarPlayLibraryModel(
            liked: account.likedSongsPlaylist,
            created: Array(account.createdPlaylists.prefix(20)),
            subscribed: Array(account.subscribedPlaylists.prefix(20)),
            isLoggedIn: true
        )
        sections += CarPlayTemplateFactory.librarySections(
            library: model,
            onEntryTap: { [weak self] entry in self?.pushLibraryEntry(entry, liked: model.liked) },
            onPlaylistTap: { [weak self] playlist in self?.pushPlaylistDetail(playlist) }
        )
        libraryTab.updateSections(sections)
        libraryTab.emptyViewTitleVariants = [String(localized: "暂无内容", bundle: AppLanguage.bundle)]
    }

    private func pushLibraryEntry(_ entry: CarPlayLibraryEntry, liked: PlaylistSummary?) {
        let context: PlayContext
        switch entry {
        case .liked:
            guard let liked else { return }
            context = .playlist(id: liked.id, name: liked.name)
        case .daily: context = .daily
        case .recents: context = .recents
        case .cloud: context = .cloud
        }
        pushTracks(title: entry.title, load: { [weak self] in
            await self?.fetchTracks(for: entry, liked: liked)
        }, context: context)
    }

    /// Fetches tracks for a given Library entry. An empty array means "no tracks" or "not logged in".
    private func fetchTracks(for entry: CarPlayLibraryEntry, liked: PlaylistSummary?) async -> [Track] {
        switch entry {
        case .liked:
            guard let liked else { return [] }
            return await content.fetchPlaylistTracks(id: liked.id, name: liked.name)
        case .daily:
            await content.fetchDailyTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.dailyTracks
        case .recents:
            await content.fetchRecentsTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.recentsTracks
        case .cloud:
            await content.fetchCloudTracks(loggedIn: AccountStore.shared.isLoggedIn)
            return content.cloudTracks
        }
    }

    // MARK: - Radar / album / artist detail

    /// Recommend tab radar tap: `radar.id` is itself a playlist id, so it goes straight through `fetchPlaylistTracks`.
    private func pushRadarPlaylist(_ radar: CarPlayRadarPlaylist) {
        pushTracks(
            title: radar.title,
            load: { [weak self] in
                guard let self else { return nil }
                return await self.content.fetchPlaylistTracks(id: radar.id, name: radar.title)
            },
            context: .playlist(id: radar.id, name: radar.title)
        )
    }

    /// Recommend tab album tap: fetch album details, play the whole album or one song.
    private func pushAlbum(_ album: AlbumSummary) {
        pushTracks(
            title: album.name,
            context: .album(id: album.id, name: album.name)
        )
    }

    /// Recommend tab artist tap: fetch the artist's hot tracks.
    private func pushArtist(_ artist: ArtistSummary) {
        pushTracks(
            title: artist.name,
            context: .artist(id: artist.id, name: artist.name)
        )
    }

    /// Generic "push tracks" helper: shows an empty template first, then fills it with `trackListTemplate` once tracks load.
    private func pushTracks(
        title: String,
        load: (() async -> [Track]?)? = nil,
        context: PlayContext
    ) {
        let loading = CPListTemplate(title: title, sections: [])
        loading.emptyViewTitleVariants = [String(localized: "正在加载…", bundle: AppLanguage.bundle)]

        guard let controller = interfaceController else { return }
        let scope = AccountStore.shared.offlineScope
        controller.pushTemplate(loading, animated: true) { [weak self, weak controller] _, _ in
            Task { @MainActor in
                guard let self, let controller, self.interfaceController === controller else { return }
                let tracks: [Track]?
                if let load { tracks = await load() }
                else { tracks = (try? await PlayerService.shared.resolve(context))?.tracks }
                guard self.interfaceController === controller, scope == AccountStore.shared.offlineScope else { return }
                guard let tracks, !tracks.isEmpty else {
                    loading.emptyViewTitleVariants = [String(localized: "暂无曲目", bundle: AppLanguage.bundle)]
                    loading.updateSections([])
                    return
                }
                let detail = CarPlayTemplateFactory.trackListTemplate(
                    title: title, trackCount: tracks.count, tracks: tracks,
                    onPlayAll: { [weak self, weak controller] in
                        guard let self, let controller, self.interfaceController === controller,
                              scope == AccountStore.shared.offlineScope else { return }
                        Self.playLoadedTracks(tracks, context: context)
                    },
                    onTrackTap: { [weak self, weak controller] track, allTracks in
                        guard let self, let controller, self.interfaceController === controller,
                              scope == AccountStore.shared.offlineScope else { return }
                        Self.playLoadedTracks(allTracks, context: context, startAt: track)
                    }
                )
                loading.updateSections(detail.sections)
            }
        }
    }

    // MARK: - Playlist detail

    /// Pushes the playlist detail template: empty template with title first, then populated once tracks load.
    private func pushPlaylistDetail(_ playlist: PlaylistSummary) {
        pushTracks(title: playlist.name, context: .playlist(id: playlist.id, name: playlist.name))
    }

    private func pushToplistDetail(_ toplist: ToplistItem) {
        pushTracks(title: toplist.name, context: .playlist(id: toplist.id, name: toplist.name))
    }

    // MARK: - Login-state rebuild

    /// When the account changes, refresh all tabs in-place without replacing the root CPTabBarTemplate
    /// (calling setRootTemplate repeatedly or while backgrounded / on NowPlaying can cause a blank CarPlay screen).
    private func rebuildAllTabs() {
        guard interfaceController != nil else { return }
        dismissCustomNowPlayingOverlay()
        content = CarPlayContentStore()
        playbackQueueTemplate = nil
        recommendPlatform = nil
        curatedPlatform = nil
        updatePlatformSwitchButtons()
        updateLibraryTab()
        updateFMTab()
        refreshNowPlayingButtons()
        scheduleFullReload(bootstrapIfNeeded: false)
    }

    /// Library-tab-only refresh (fired when `userPlaylists` changes; doesn't trigger another network roundtrip).
    private func refreshLibraryTab() {
        Task { @MainActor in updateLibraryTab() }
    }
}

// MARK: - CPNowPlayingTemplateObserver

// CPNowPlayingTemplateObserver isn't @MainActor-annotated, so the callbacks have to be declared
// nonisolated and hop back onto the main actor themselves.
extension CarPlayConnector: CPNowPlayingTemplateObserver {

    public nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in self.showQueue() }
    }

    public nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in self.showAlbumOrArtistOfCurrentTrack() }
    }
}
#endif
