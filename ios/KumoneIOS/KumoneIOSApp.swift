import SwiftUI
import KumoneIOSFeature
import KumoneCore

@main
struct KumoneIOSApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var downloadDelegate

    init() {
        // iOS 这边之前漏了这一步：导入的歌词字体只在 macOS 入口注册过，
        // 冷启动后字体没登记回进程，歌词就静默回落成系统字体。
        LyricFont.registerSelection()
        // 启动时异步清理 6 小时前的残留临时文件，避免临时目录长期膨胀。
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            let cutoff = Date().addingTimeInterval(-6 * 3600)
            guard let items = try? fm.contentsOfDirectory(
                at: tmp, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
            ) else { return }
            for url in items {
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mtime < cutoff { try? fm.removeItem(at: url) }
            }
        }
        #if ANTUNES_SIDELOAD
        CarPlayAccess.shared.configure(audioEntitlement: InstalledCarPlayPermission.read())
        #else
        CarPlayAccess.shared.configure(audioEntitlement: nil)
        #endif
    }
    var body: some Scene {
        WindowGroup {
            IOSMainWindow()
        }
    }
}

final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        OfflineDownloadEvents.handleBackgroundSession(identifier: identifier, completion: completionHandler)
    }
}

// MARK: - CarPlay

import CarPlay
import UIKit

/// CarPlay template scene delegate — instantiated automatically by UIApplicationSceneManifest in Info.plist.
/// It just forwards the connect/disconnect callbacks into `CarPlayConnector` inside KumoneCore;
/// the app target itself stays as a thin bridge and owns no CarPlay logic of its own.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {}

extension CarPlaySceneDelegate {
    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didConnect(interfaceController: interfaceController, window: scene.carWindow)
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnect interfaceController: CPInterfaceController
    ) {
        CarPlayConnector.shared.didDisconnect(interfaceController: interfaceController)
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        CarPlayConnector.shared.sceneWillEnterForeground()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        CarPlayConnector.shared.sceneDidBecomeActive()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        CarPlayConnector.shared.sceneDidEnterBackground()
    }
}

#if ANTUNES_SIDELOAD
import Darwin
import Security

/// Read only this running process. The input IPA and the embedded profile may
/// describe completely different permissions from the installed signature.
private enum InstalledCarPlayPermission {
    private typealias CreateTask = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    private typealias CopyEntitlement = @convention(c) (
        CFTypeRef, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?
    ) -> Unmanaged<CFTypeRef>?

    static func read() -> Bool? {
        // SecTask isn't a public iOS SDK API. Keep it out of store builds and
        // treat an unavailable query as unknown, never as permission granted.
        guard let library = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else { return nil }
        defer { dlclose(library) }
        guard let create = dlsym(library, "SecTaskCreateFromSelf"),
              let copy = dlsym(library, "SecTaskCopyValueForEntitlement") else { return nil }
        let makeTask = unsafeBitCast(create, to: CreateTask.self)
        let valueForKey = unsafeBitCast(copy, to: CopyEntitlement.self)
        guard let task = makeTask(nil)?.takeRetainedValue() else { return nil }
        var failure: Unmanaged<CFError>?
        let result = valueForKey(task, "com.apple.developer.carplay-audio" as CFString, &failure)?.takeRetainedValue()
        if let error = failure?.takeRetainedValue() {
            if CFErrorGetCode(error) == Int(errSecMissingEntitlement) { return false }
            return nil
        }
        guard let result, CFGetTypeID(result) == CFBooleanGetTypeID() else { return false }
        return result as? Bool
    }
}
#endif
