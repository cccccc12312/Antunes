#if os(iOS)
import SwiftUI
import UIKit

/// iOS 26 以下系统专用播放页「更多」菜单按钮（原生 `UIButton` + `UIMenu`）。
///
/// 原因：在 iOS 16–18 上，SwiftUI `Menu` 内部嵌套带 `@State`/`@Environment` 条件分支的
/// `PlayerSubmenu` 时，展开子菜单会触发菜单子树重建，叠加播放页高频刷新，导致可展开子菜单
/// 在用户尚未操作时就被系统自动关闭。改用 `UIDeferredMenuElement.uncached` 在点击瞬间
/// 构建一次性纯 UIKit `UIMenu` 树，并在 `updateUIView` 中永不替换 `button.menu`，彻底避免
/// 展开子菜单被自动收起。
struct IOSLegacyPlayerMoreMenuButton: UIViewRepresentable {
    struct Configuration {
        let track: Track
        let player: PlayerService
        let account: AccountStore
        let settings: SettingsManager
        let artworkFlow: Binding<Bool>
        let showsBottomActions: Bool
        let showsAirPlay: Bool
        let showsPlaybackMode: Bool
        let onComments: () -> Void
        let onLyricSize: () -> Void
        let onBottomActions: (() -> Void)?
        let onAddToPlaylist: () -> Void
        let onSoundEffects: (() -> Void)?
        let onAirPlay: (() -> Void)?
        var onDLNA: (() -> Void)? = nil
        let onEditRepeatCount: () -> Void
        let onOpenLogin: () -> Void
        let symbolSize: CGFloat
        let symbolWeight: UIImage.SymbolWeight
        let tintColor: UIColor
    }

    let config: Configuration

    func makeCoordinator() -> Coordinator {
        Coordinator(config: config)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = "更多操作"
        button.accessibilityIdentifier = "immersiveMoreMenu"
        applyIcon(to: button)
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator] completion in
                Task { @MainActor in
                    completion(coordinator?.buildMenuElements() ?? [])
                }
            }
        ])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.config = config
        applyIcon(to: button)
        // 绝不在此替换 button.menu：菜单展开期间替换会强制关闭二级子菜单。
    }

    private func applyIcon(to button: UIButton) {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: config.symbolSize, weight: config.symbolWeight)
        button.setImage(UIImage(systemName: "ellipsis", withConfiguration: symbolConfig), for: .normal)
        button.tintColor = config.tintColor
    }

    @MainActor
    final class Coordinator {
        var config: Configuration

        init(config: Configuration) {
            self.config = config
        }

        func buildMenuElements() -> [UIMenuElement] {
            let c = config
            let track = c.track
            let player = c.player
            let settings = c.settings
            var sections: [UIMenuElement] = []

            // 1. 评论 / 播放来源 / 歌词来源
            var topGroup: [UIMenuElement] = []
            if SongCommentsMenuButton.isAvailable(for: track) {
                topGroup.append(UIAction(title: String(localized: "查看评论", bundle: AppLanguage.bundle), image: UIImage(systemName: "text.bubble")) { _ in
                    c.onComments()
                })
            }
            topGroup.append(buildPlaybackSourceMenu(player: player))
            topGroup.append(buildLyricsSourceMenu(player: player, track: track))
            sections.append(UIMenu(options: .displayInline, children: topGroup))

            // 2. 美化 / 下载
            var midGroup: [UIMenuElement] = [
                buildBeautifyMenu(settings: settings, artworkFlow: c.artworkFlow,
                                  showsBottomActions: c.showsBottomActions,
                                  onLyricSize: c.onLyricSize, onBottomActions: c.onBottomActions)
            ]
            midGroup.append(contentsOf: buildDownloadActions(track: track, account: c.account,
                                                             settings: settings, onOpenLogin: c.onOpenLogin))
            sections.append(UIMenu(options: .displayInline, children: midGroup))

            // 3. AirPlay / 加入歌单
            var playlistGroup: [UIMenuElement] = []
            if c.showsAirPlay, let onAirPlay = c.onAirPlay {
                playlistGroup.append(UIAction(title: "AirPlay", image: UIImage(systemName: "airplayaudio")) { _ in
                    onAirPlay()
                })
            }
            playlistGroup.append(UIAction(title: String(localized: "加入歌单…", bundle: AppLanguage.bundle), image: UIImage(systemName: "music.note.list")) { _ in
                c.onAddToPlaylist()
            })
            sections.append(UIMenu(options: .displayInline, children: playlistGroup))

            // 4. 音效 / 播放模式 / 睡眠定时
            var bottomGroup: [UIMenuElement] = []
            if let onSoundEffects = c.onSoundEffects {
                bottomGroup.append(UIAction(title: String(localized: "音效", bundle: AppLanguage.bundle), image: UIImage(systemName: "waveform")) { _ in
                    onSoundEffects()
                })
            }
            if c.showsPlaybackMode {
                bottomGroup.append(buildPlaybackModeMenu(player: player, onEditRepeatCount: c.onEditRepeatCount))
            }
            bottomGroup.append(buildSleepTimerMenu(player: player))
            if let onDLNA = c.onDLNA {
                let connected = DLNACastService.shared.connectedDevice
                let dlnaTitle = connected.map { "DLNA（\($0.name)）" } ?? "DLNA"
                bottomGroup.append(UIAction(
                    title: dlnaTitle,
                    image: UIImage(systemName: "hifispeaker.2"),
                    state: connected != nil ? .on : .off
                ) { _ in
                    onDLNA()
                })
            }
            sections.append(UIMenu(options: .displayInline, children: bottomGroup))

            return sections
        }

        private func buildPlaybackSourceMenu(player: PlayerService) -> UIMenu {
            let playbackSources = PlaybackSources.shared
            let current = playbackSources.mode
            let items = PlaybackSources.Mode.allCases.map { mode in
                UIAction(
                    title: mode.title,
                    image: current == mode ? UIImage(systemName: "checkmark") : nil
                ) { _ in
                    guard playbackSources.mode != mode else { return }
                    playbackSources.setMode(mode)
                    player.reloadCurrentTrackForSourceChange()
                    ToastCenter.shared.show(String(localized: "播放来源已切换为：\(mode.title)", bundle: AppLanguage.bundle))
                }
            }
            return UIMenu(title: String(localized: "播放来源", bundle: AppLanguage.bundle), image: UIImage(systemName: "antenna.radiowaves.left.and.right"), children: items)
        }

        private func buildLyricsSourceMenu(player: PlayerService, track: Track) -> UIMenu {
            let active = player.lyricsSource(for: track)
            let items = player.availableLyricsSources(for: track).map { source in
                UIAction(
                    title: source.title,
                    image: active == source ? UIImage(systemName: "checkmark") : nil
                ) { _ in
                    player.selectLyricsSource(source, for: track)
                }
            }
            return UIMenu(title: String(localized: "歌词来源", bundle: AppLanguage.bundle), image: UIImage(systemName: "text.quote"), children: items)
        }

        private func buildBeautifyMenu(
            settings: SettingsManager,
            artworkFlow: Binding<Bool>,
            showsBottomActions: Bool,
            onLyricSize: @escaping () -> Void,
            onBottomActions: (() -> Void)?
        ) -> UIMenu {
            var items: [UIMenuElement] = [
                UIAction(title: String(localized: "歌词显示", bundle: AppLanguage.bundle), image: UIImage(systemName: "textformat.size")) { _ in onLyricSize() }
            ]
            if showsBottomActions, let onBottomActions {
                items.append(UIAction(title: String(localized: "底部常用功能", bundle: AppLanguage.bundle), image: UIImage(systemName: "slider.horizontal.3")) { _ in
                    onBottomActions()
                })
            }
            items.append(UIAction(
                title: String(localized: "Apple Music 播放器", bundle: AppLanguage.bundle),
                image: UIImage(systemName: "music.note"),
                state: settings.appleMusicPlayerEnabled ? .on : .off
            ) { _ in
                settings.appleMusicPlayerEnabled.toggle()
            })
            items.append(UIAction(
                title: String(localized: "背景流光", bundle: AppLanguage.bundle),
                image: UIImage(systemName: "sparkles"),
                state: artworkFlow.wrappedValue ? .on : .off
            ) { _ in
                artworkFlow.wrappedValue.toggle()
            })
            items.append(UIAction(
                title: String(localized: "播放时收起操控栏", bundle: AppLanguage.bundle),
                image: UIImage(systemName: "rectangle.compress.vertical"),
                state: settings.hideTransportWhilePlaying ? .on : .off
            ) { _ in
                settings.hideTransportWhilePlaying.toggle()
            })
            return UIMenu(title: String(localized: "美化", bundle: AppLanguage.bundle), image: UIImage(systemName: "sparkles"), children: items)
        }

        private func buildDownloadActions(
            track: Track,
            account: AccountStore,
            settings: SettingsManager,
            onOpenLogin: @escaping () -> Void
        ) -> [UIMenuElement] {
            let downloads = DownloadManager.shared
            let job = downloads.trackState(for: track.id).value.menuJob
            if let job, job.status == .complete {
                return [UIAction(title: String(localized: "移除下载", bundle: AppLanguage.bundle), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                    Task { await downloads.deleteLocalAudio(trackID: track.id) }
                }]
            }
            if let job, [.queued, .resolving, .downloading, .verifying, .waitingNetwork].contains(job.status) {
                var items: [UIMenuElement] = []
                if job.status != .verifying {
                    items.append(UIAction(title: String(localized: "暂停下载", bundle: AppLanguage.bundle), image: UIImage(systemName: "pause")) { _ in
                        Task { await downloads.pause(job.id) }
                    })
                }
                items.append(UIAction(title: String(localized: "取消下载", bundle: AppLanguage.bundle), image: UIImage(systemName: "xmark"), attributes: .destructive) { _ in
                    Task { await downloads.cancel(job.id) }
                })
                return items
            }
            if let job, job.status.canResume {
                return [UIAction(title: String(localized: "继续下载", bundle: AppLanguage.bundle), image: UIImage(systemName: "play")) { _ in
                    MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
                        Task { await downloads.resume(job.id, allowsMetered: metered) }
                    }
                }]
            }
            return [UIAction(title: String(localized: "下载", bundle: AppLanguage.bundle), image: UIImage(systemName: "arrow.down.circle")) { _ in
                guard account.canDownload else { onOpenLogin(); return }
                if downloads.accountScope == nil, let scope = account.offlineScope {
                    downloads.activate(accountScope: scope)
                }
                MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
                    Task { await downloads.enqueue(track: track, quality: settings.downloadQuality.rawValue, allowsMetered: metered) }
                }
            }]
        }

        private func buildPlaybackModeMenu(player: PlayerService, onEditRepeatCount: @escaping () -> Void) -> UIMenu {
            let title: String
            let icon: String
            if player.repeatMode == .one {
                title = String(localized: "单曲循环", bundle: AppLanguage.bundle); icon = "repeat.1"
            } else if player.shuffleEnabled {
                title = String(localized: "随机播放", bundle: AppLanguage.bundle); icon = "shuffle"
            } else {
                title = String(localized: "列表循环", bundle: AppLanguage.bundle); icon = "repeat"
            }
            let isShuffle = player.repeatMode != .one && player.shuffleEnabled
            let isLoopAll = player.repeatMode != .one && !player.shuffleEnabled
            let isLoopOne = player.repeatMode == .one

            let repeatTitle = player.repeatPassesLeft > 0
                ? String(localized: "单曲循环次数 · 剩余 \(player.repeatPassesLeft) 遍", bundle: AppLanguage.bundle)
                : String(localized: "单曲循环次数", bundle: AppLanguage.bundle)
            let repeatAction = UIAction(
                title: repeatTitle,
                image: UIImage(systemName: "number"),
                attributes: (player.isFMMode || player.isStyleRadioMode || player.currentTrack == nil) ? .disabled : []
            ) { _ in
                onEditRepeatCount()
            }

            let items: [UIMenuElement] = [
                UIAction(title: String(localized: "随机播放", bundle: AppLanguage.bundle), image: UIImage(systemName: isShuffle ? "checkmark" : "shuffle")) { _ in
                    player.applyPlaybackMode(.shuffle)
                },
                UIAction(title: String(localized: "列表循环", bundle: AppLanguage.bundle), image: UIImage(systemName: isLoopAll ? "checkmark" : "repeat")) { _ in
                    player.applyPlaybackMode(.loopAll)
                },
                UIAction(title: String(localized: "单曲循环", bundle: AppLanguage.bundle), image: UIImage(systemName: isLoopOne ? "checkmark" : "repeat.1")) { _ in
                    player.applyPlaybackMode(.loopOne)
                },
                repeatAction,
            ]
            return UIMenu(title: title, image: UIImage(systemName: icon), children: items)
        }

        private func buildSleepTimerMenu(player: PlayerService) -> UIMenu {
            let sleepTimer = player.sleepTimer
            let hasTrack = player.hasCurrentTrack
            let title: String
            var items: [UIMenuElement] = []

            switch sleepTimer.state {
            case .inactive:
                title = String(localized: "睡眠定时", bundle: AppLanguage.bundle)
            case .countdown(let deadline):
                let rem = Formatters.duration(max(0, deadline.timeIntervalSinceNow))
                title = String.localizedStringWithFormat(String(localized: "睡眠定时（剩余 %@）", bundle: AppLanguage.bundle), rem)
                let status = String.localizedStringWithFormat(String(localized: "剩余 %@", bundle: AppLanguage.bundle), rem)
                items.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: status, image: UIImage(systemName: "timer"), attributes: .disabled) { _ in }
                ]))
            case .endOfCurrentTrack:
                title = String(localized: "睡眠定时（本曲结束）", bundle: AppLanguage.bundle)
                items.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: String(localized: "将在当前歌曲结束时停止", bundle: AppLanguage.bundle), image: UIImage(systemName: "timer"), attributes: .disabled) { _ in }
                ]))
            }

            let disabledAttr: UIMenuElement.Attributes = hasTrack ? [] : .disabled
            var presetItems: [UIMenuElement] = [15, 30, 45, 60, 90].map { minutes in
                UIAction(title: String(localized: "\(minutes) 分钟", bundle: AppLanguage.bundle), attributes: disabledAttr) { _ in
                    sleepTimer.schedule(afterMinutes: minutes)
                }
            }
            presetItems.append(UIAction(
                title: String(localized: "当前歌曲结束时停止", bundle: AppLanguage.bundle),
                image: UIImage(systemName: "music.note"),
                attributes: disabledAttr
            ) { _ in
                sleepTimer.scheduleAtEndOfCurrentTrack()
            })
            items.append(UIMenu(options: .displayInline, children: presetItems))

            if sleepTimer.state.isActive {
                items.append(UIMenu(options: .displayInline, children: [
                    UIAction(title: String(localized: "取消睡眠定时", bundle: AppLanguage.bundle), attributes: .destructive) { _ in
                        sleepTimer.cancel()
                    }
                ]))
            }

            let icon = sleepTimer.state.isActive ? "timer.circle.fill" : "timer"
            return UIMenu(
                title: title,
                image: UIImage(systemName: icon),
                children: items
            )
        }
    }
}
#endif
