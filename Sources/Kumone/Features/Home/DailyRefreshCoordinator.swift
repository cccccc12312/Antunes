import Foundation
import SwiftUI

/// 推荐页、精选页、每日推荐的统一每日刷新协调器：
/// 1. 当天首次冷启动时，自动静默刷新一次；
/// 2. 应用在前台时，精准在每天 00:00 触发静默刷新；
/// 3. 也支持各页面手动下拉刷新后联动子模块。
@MainActor
final class DailyRefreshCoordinator: ObservableObject {
    static let shared = DailyRefreshCoordinator()

    @Published private(set) var refreshToken: Int = 0
    @Published private(set) var homeRefreshToken: Int = 0

    private let lastRefreshDayKey = "discovery.lastDailyAutoRefreshDay"
    private var midnightTask: Task<Void, Never>?
    private var dayChangeObserver: NSObjectProtocol?
    private var isForeground = false
    private var didCheckColdStart = false

    private init() {
        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDayBoundaryIfForeground()
            }
        }
    }

    /// 冷启动检查：如果今天还没有自动刷新过，则静默触发一次全量发现页刷新。
    func handleColdStartIfNeeded() {
        guard !didCheckColdStart else { return }
        didCheckColdStart = true
        let today = Self.dayKey(for: Date())
        let last = UserDefaults.standard.string(forKey: lastRefreshDayKey)
        if last != today {
            UserDefaults.standard.set(today, forKey: lastRefreshDayKey)
            triggerDailyRefresh()
        }
    }

    func updateScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            handleColdStartIfNeeded()
            handleDayBoundaryIfForeground()
            scheduleNextMidnight()
        case .inactive, .background:
            isForeground = false
            midnightTask?.cancel()
            midnightTask = nil
        @unknown default:
            break
        }
    }

    /// 手动下拉多平台推荐页时，同步通知内嵌的各平台推荐模块刷新。
    func triggerHomeManualRefresh() {
        homeRefreshToken &+= 1
    }

    private func handleDayBoundaryIfForeground() {
        guard isForeground else { return }
        let today = Self.dayKey(for: Date())
        let last = UserDefaults.standard.string(forKey: lastRefreshDayKey)
        guard last != today else { return }
        UserDefaults.standard.set(today, forKey: lastRefreshDayKey)
        triggerDailyRefresh()
    }

    private func scheduleNextMidnight() {
        midnightTask?.cancel()
        let now = Date()
        let calendar = Calendar.current
        guard let nextMidnight = calendar.nextDate(
            after: now,
            matching: DateComponents(hour: 0, minute: 0, second: 0),
            matchingPolicy: .nextTime
        ) else { return }
        let delay = max(1, nextMidnight.timeIntervalSince(now) + 0.2)
        midnightTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isForeground else { return }
            let today = Self.dayKey(for: Date())
            UserDefaults.standard.set(today, forKey: self.lastRefreshDayKey)
            self.triggerDailyRefresh()
            self.scheduleNextMidnight()
        }
    }

    private func triggerDailyRefresh() {
        RecommendationSongLists.invalidateDailyCache()
        ExtraExploreCache.shared.clear(platform: .qishui)
        ExtraExploreCache.shared.clear(platform: .kugou)
        ExtraExploreCache.shared.clear(platform: .bodian)
        ExtraExploreCache.shared.clear(platform: .spotify)
        ExtraExploreCache.shared.clear(platform: .appleMusic)
        refreshToken &+= 1
    }

    private static func dayKey(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }
}
