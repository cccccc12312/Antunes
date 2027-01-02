import Foundation

@MainActor
final class StorageSpaceModel: ObservableObject {
    @Published private(set) var snapshot: StorageUsageSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var isClearing = false
    @Published private(set) var clearingCategory: StorageCategory?
    @Published private(set) var message: String?
    private let reader: StorageUsageReader
    private let audio: OfflineStore
    private let images: ImageCache
    private let accountScope: @MainActor () -> String?

    init(reader: StorageUsageReader? = nil, audio: OfflineStore = .shared, images: ImageCache = .shared,
         accountScope: @escaping @MainActor () -> String? = { AccountStore.shared.offlineScope }) {
        self.audio = audio
        self.images = images
        let musicCaches = Self.musicCacheDirectories
        self.reader = reader ?? StorageUsageReader(
            roots: KumonePaths.storageRoots + [images.directory, KumonePaths.motionCovers, Bundle.main.bundleURL] + musicCaches,
            imageDirectory: images.directory, motionCoverDirectory: KumonePaths.motionCovers,
            musicCacheDirectories: musicCaches,
            downloadDirectory: audio.directory.appendingPathComponent("downloads"),
            volumeURL: KumonePaths.applicationSupport)
        self.accountScope = accountScope
    }

    /// The song cache the player on this platform actually writes to.
    static var musicCacheDirectories: [URL] {
        #if os(macOS)
        [KumoneDirectories.caches("Audio")]
        #else
        [AudioCache.shared.directory, FLACFileStore.directory, CustomSourceAudioFiles.cacheDirectory]
        #endif
    }

    func reload(clearMessage: Bool = true) async {
        guard !isLoading else { return }
        if clearMessage { message = nil }
        isLoading = true
        defer { isLoading = false }
        do {
            let files = try await audio.storageFiles()
            snapshot = await reader.read(audioFiles: files, accountScope: accountScope())
        } catch {
            // Image usage remains useful when the audio index cannot be read.
            var result = await reader.read(audioFiles: [], accountScope: accountScope())
            result.partial = true
            result.unavailableCategories = [.musicCache, .downloads, .appData]
            snapshot = result
            message = String(localized: "部分存储信息不可用", bundle: AppLanguage.bundle)
        }
    }

    func clear(_ category: StorageCategory) async {
        guard !isClearing, !isLoading else { return }
        isClearing = true
        clearingCategory = category
        message = nil
        defer { isClearing = false; clearingCategory = nil }
        do {
            switch category {
            case .imageCache:
                try await images.clear()
                MotionCoverStore.shared.clear()
                message = String(localized: "图片缓存已清除", bundle: AppLanguage.bundle)
            case .musicCache:
                #if os(macOS)
                await EngineAudioCache.shared.removeAll()
                #else
                let custom = try await CustomSourceAudioFiles.shared.clearUnused()
                guard custom != .busy else {
                    message = String(localized: "正在获取歌曲，请稍后再清理", bundle: AppLanguage.bundle)
                    return
                }
                try await AudioCache.shared.clear()
                FLACFileStore.clearAll()
                #endif
                await DownloadManager.shared.refreshCachedTracks()
                #if os(iOS)
                if custom == .inUse {
                    message = String(localized: "已清理可释放的缓存，正在使用的音频已保留", bundle: AppLanguage.bundle)
                } else {
                    message = String(localized: "歌曲缓存已清除", bundle: AppLanguage.bundle)
                }
                #else
                message = String(localized: "歌曲缓存已清除", bundle: AppLanguage.bundle)
                #endif
            default: return
            }
        } catch { message = String(localized: "缓存清除失败", bundle: AppLanguage.bundle) }
        await reload(clearMessage: false)
    }
}
