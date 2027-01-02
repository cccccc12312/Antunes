import SwiftUI

struct SleepTimerMenu: View {
    @ObservedObject private var player: PlayerService
    @ObservedObject private var sleepTimer: SleepTimer

    init(player: PlayerService) {
        _player = ObservedObject(wrappedValue: player)
        _sleepTimer = ObservedObject(wrappedValue: player.sleepTimer)
    }

    var body: some View {
        PlayerSubmenu {
            menuItems
        } label: {
            Label(menuTitle, systemImage: sleepTimer.state.isActive ? "timer.circle.fill" : "timer")
        }
        .disabled(!player.hasCurrentTrack && !sleepTimer.state.isActive)
    }

    @ViewBuilder
    fileprivate var menuItems: some View {
        if let activeStatus {
            Label(activeStatus, systemImage: "timer")
                .disabled(true)
            Divider()
        }

        ForEach([15, 30, 45, 60, 90], id: \.self) { minutes in
            Button(String(localized: "\(minutes) 分钟", bundle: AppLanguage.bundle)) {
                sleepTimer.schedule(afterMinutes: minutes)
            }
            .disabled(!player.hasCurrentTrack)
        }

        Button {
            sleepTimer.scheduleAtEndOfCurrentTrack()
        } label: {
            Label("当前歌曲结束时停止", systemImage: "music.note")
        }
        .disabled(!player.hasCurrentTrack)

        if sleepTimer.state.isActive {
            Divider()
            Button("取消睡眠定时", role: .destructive) {
                sleepTimer.cancel()
            }
        }
    }

    private var menuTitle: String {
        switch sleepTimer.state {
        case .inactive:
            return String(localized: "睡眠定时", bundle: AppLanguage.bundle)
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "睡眠定时（剩余 %@）", bundle: AppLanguage.bundle),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "睡眠定时（本曲结束）", bundle: AppLanguage.bundle)
        }
    }

    private var activeStatus: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown:
            return String.localizedStringWithFormat(
                String(localized: "剩余 %@", bundle: AppLanguage.bundle),
                remainingDuration
            )
        case .endOfCurrentTrack:
            return String(localized: "将在当前歌曲结束时停止", bundle: AppLanguage.bundle)
        }
    }

    private var remainingDuration: String {
        guard case .countdown(let deadline) = sleepTimer.state else { return "" }
        return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
    }
}

struct SleepTimerSettingsRow: View {
    @ObservedObject private var player: PlayerService
    @ObservedObject private var sleepTimer: SleepTimer

    init(player: PlayerService) {
        _player = ObservedObject(wrappedValue: player)
        _sleepTimer = ObservedObject(wrappedValue: player.sleepTimer)
    }

    var body: some View {
        HStack {
            Text("睡眠定时")
            Spacer()
            if let badge = activeBadge {
                Text(badge)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Menu {
                SleepTimerMenu(player: player).menuItems
            } label: {
                Image(systemName: sleepTimer.state.isActive ? "timer.circle.fill" : "timer")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(sleepTimer.state.isActive ? Theme.accent : .primary)
                    .frame(minWidth: 32, minHeight: 32, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .disabled(!player.hasCurrentTrack && !sleepTimer.state.isActive)
            .accessibilityLabel("睡眠定时")
        }
    }

    private var activeBadge: String? {
        switch sleepTimer.state {
        case .inactive:
            return nil
        case .countdown(let deadline):
            return Formatters.duration(max(0, deadline.timeIntervalSinceNow))
        case .endOfCurrentTrack:
            return String(localized: "本曲结束", bundle: AppLanguage.bundle)
        }
    }
}
