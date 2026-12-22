import SwiftUI

struct PlaybackLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task {
                await SyncService.shared.start()
                #if os(iOS)
                // 冷启动只跑这一次：设置里开了自动续播才出声（见
                // `PlayerService.autoResumeOnLaunchIfNeeded`）。
                DualPlayback.shared.main.autoResumeOnLaunchIfNeeded()
                if DualPlayback.shared.enabled { DualPlayback.shared.auxiliary.autoResumeOnLaunchIfNeeded() }
                #endif
            }
            #if os(macOS)
            .onChange(of: scenePhase) { _, phase in
                PlayerService.shared.checkpointPlayback()
                Task { await SyncService.shared.setForeground(phase == .active) }
            }
            #else
            .onChange(of: scenePhase) { phase in
                DualPlayback.shared.main.checkpointPlayback()
                if DualPlayback.shared.enabled { DualPlayback.shared.auxiliary.checkpointPlayback() }
                Task { await SyncService.shared.setForeground(phase == .active) }
            }
            #endif
    }
}
