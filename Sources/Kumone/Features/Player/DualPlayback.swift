import SwiftUI
#if os(iOS)
import Combine

@MainActor
final class DualPlayback: ObservableObject {
    static let shared = DualPlayback()
    static var explicitTarget: PlayerService?
    @Published private(set) var focused: PlayerService
    @Published private(set) var swapped: Bool
    @Published private(set) var enabled: Bool
    private var pair: Task<Void, Never>?

    var main: PlayerService { swapped ? PlayerService.secondPlayer() : .primary }
    var auxiliary: PlayerService { swapped ? .primary : PlayerService.secondPlayer() }

    private init() {
        let defaults = UserDefaults.standard
        swapped = defaults.bool(forKey: "dualPlayerSwapped")
        enabled = defaults.bool(forKey: "dualPlayerBar")
        focused = .primary
        if enabled { _ = PlayerService.secondPlayer() }
        if enabled && defaults.object(forKey: "dualPlayerFocusSecond") != nil {
            select(defaults.bool(forKey: "dualPlayerFocusSecond") ? PlayerService.secondPlayer() : .primary)
        } else {
            select(main)
        }
    }

    func configure(_ value: Bool) {
        guard enabled != value else { return }
        if value {
            _ = auxiliary
        } else {
            pair?.cancel()
            main.releasePair()
            auxiliary.pause()
            auxiliary.showNowPlaying = false
            select(main)
        }
        enabled = value
    }

    func select(_ deck: PlayerService) {
        guard focused !== deck else { return }
        deck.startsWithCurrentOfficial = focused.startsWithCurrentOfficial
        UserDefaults.standard.set(deck.second, forKey: "dualPlayerFocusSecond")
        PlayerService.selected = deck
        focused = deck
        let system = NowPlayingManager.shared
        system.attach(to: deck)
        if let track = deck.currentTrack {
            system.updateMetadata(for: track, duration: deck.duration)
            system.updateElapsed(deck.progress, rate: deck.isPlaying ? 1 : 0)
        }
        CarPlayConnector.shared.playbackTargetChanged()
    }

    func play(on deck: PlayerService, action: () -> Void) {
        select(deck)
        Self.explicitTarget = deck
        defer { Self.explicitTarget = nil }
        action()
    }

    func swap() {
        swapped.toggle()
        UserDefaults.standard.set(swapped, forKey: "dualPlayerSwapped")
    }

    func toggleBoth() {
        let loaded = [main, auxiliary].filter(\.hasCurrentTrack)
        guard !loaded.isEmpty else { return }
        pair?.cancel()
        if loaded.allSatisfy(\.isPlaying) {
            loaded.forEach { $0.pause() }
        } else if loaded.count == 2 && loaded.allSatisfy({ !$0.isPlaying }) {
            loaded.forEach { $0.preparePair() }
            pair = Task { @MainActor in
                // Don't hold a working stream indefinitely if its partner is offline.
                for _ in 0..<500 {
                    if !loaded.allSatisfy(\.awaitingPair) || loaded.allSatisfy(\.pairReady) { break }
                    try? await Task.sleep(for: .milliseconds(20))
                    if Task.isCancelled { return }
                }
                loaded.forEach { $0.releasePair() }
            }
        } else {
            for deck in loaded where !deck.isPlaying { deck.togglePlayPause() }
        }
    }
}

struct DualPlayerDock: View {
    var landscape = false
    static let rowHeight: CGFloat = 56
    private static let rowGap: CGFloat = 7
    static let firstRowCenter = rowHeight + rowGap + rowHeight / 2

    @ObservedObject private var decks = DualPlayback.shared
    @State private var mix = false

    private var togetherButton: some View {
        TogetherButton(first: decks.main, second: decks.auxiliary)
            .appContextMenu("双播放器") {
                Button("音量与平衡") { mix = true }
                Button("互换主副播放器") { decks.swap() }
            }
    }

    var body: some View {
        Group {
            if landscape {
                HStack(spacing: 8) {
                    togetherButton
                    DualPlayerRow(deck: decks.main, label: "主", selected: decks.main === decks.focused)
                        .frame(maxWidth: .infinity)
                    DualPlayerRow(deck: decks.auxiliary, label: "副", selected: decks.auxiliary === decks.focused)
                        .frame(maxWidth: .infinity)
                }
                .padding(.trailing, Self.rowHeight + 8)
            } else {
                VStack(spacing: Self.rowGap) {
                    DualPlayerRow(deck: decks.main, label: "主", selected: decks.main === decks.focused)
                        .padding(.trailing, Self.rowHeight + 8)
                    HStack(spacing: 8) {
                        DualPlayerRow(deck: decks.auxiliary, label: "副", selected: decks.auxiliary === decks.focused)
                        togetherButton
                    }
                }
            }
        }
        .sheet(isPresented: $mix) {
            DeckLevels(first: decks.main, second: decks.auxiliary)
                .presentationDetents([.medium, .large])
        }
    }
}

private struct DualPlayerRow: View {
    @ObservedObject var deck: PlayerService
    let label: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button {
                DualPlayback.shared.select(deck)
                if deck.hasCurrentTrack { deck.showNowPlaying = true }
                else { ToastCenter.shared.show(String(localized: "已选中\(L(label))播放器，点选歌曲开始播放", bundle: AppLanguage.bundle)) }
            } label: {
                HStack(spacing: 8) {
                    CachedAsyncImage(url: deck.currentTrack?.album.picUrl?.resizedImageURL(96), animated: false)
                        .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(deck.currentTrack?.name ?? L(label + "播放器")).font(.subheadline.weight(.semibold))
                        HStack(spacing: 4) {
                            Text(L(label)).font(.caption2.bold()).foregroundStyle(selected ? Theme.accent : Color.secondary)
                            Text(deck.currentTrack?.artistNames ?? L("点此选择歌单")).font(.caption).foregroundStyle(.secondary)
                        }
                        DeckProgress(clock: deck.clock, duration: deck.duration)
                    }.lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button {
                DualPlayback.shared.select(deck)
                deck.togglePlayPause()
            } label: {
                Image(systemName: deck.isPlaying ? "pause.fill" : "play.fill").frame(width: 42,height: 48)
            }
            .disabled(!deck.hasCurrentTrack)
            .accessibilityLabel(label + (deck.isPlaying ? "暂停" : "播放"))
            Button {
                DualPlayback.shared.select(deck)
                deck.next()
            } label: {
                Image(systemName: "forward.fill").frame(width: 42,height: 48)
            }
            .disabled(!deck.hasCurrentTrack)
            .accessibilityLabel(label + "下一首")
        }
        .buttonStyle(.plain)
        .padding(.leading, 9).padding(.trailing, 5).frame(height: DualPlayerDock.rowHeight)
        .compatGlass(in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.accent.opacity(selected ? 0.55 : 0), lineWidth: 1.5).allowsHitTesting(false))
        .appContextMenu(label + "播放器") {
            Button("设为当前播放器") { DualPlayback.shared.select(deck) }
            if deck.hasCurrentTrack {
                Button("上一首") { DualPlayback.shared.select(deck); deck.previous() }
            }
        }
    }
}

private struct DeckProgress: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Color.secondary.opacity(0.2))
                .overlay(alignment: .leading) {
                    Capsule().fill(Theme.accent).frame(width: geo.size.width * (duration > 0 ? min(1,max(0,clock.progress/duration)) : 0))
                }
        }.frame(height: 2)
    }
}

private struct TogetherButton: View {
    @ObservedObject var first: PlayerService
    @ObservedObject var second: PlayerService
    var body: some View {
        let loaded = [first,second].filter(\.hasCurrentTrack)
        let pause = !loaded.isEmpty && loaded.allSatisfy(\.isPlaying)
        Button { DualPlayback.shared.toggleBoth() } label: {
            Image(systemName: pause ? "pause.fill" : "play.fill")
                .font(.title3).foregroundStyle(Theme.onAccent)
                .frame(width: DualPlayerDock.rowHeight, height: DualPlayerDock.rowHeight).background(Theme.accent, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pause ? "全部暂停" : "全部播放")
        .accessibilityHint("长按调节音量或互换播放器")
    }
}

private struct DeckLevels: View {
    @ObservedObject var first: PlayerService
    @ObservedObject var second: PlayerService
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("主播放器") { Slider(value: $first.volume, in: 0...1) }
                Section("副播放器") { Slider(value: $second.volume, in: 0...1) }
                Section("平衡 · 左主右副") {
                    Slider(value: Binding<Float>(get: {
                        let total = first.volume + second.volume
                        return total > 0 ? second.volume / total : 0.5
                    }, set: { fraction in
                        let peak = max(first.volume, second.volume)
                        let gain = peak / max(fraction, 1 - fraction)
                        first.volume = gain * (1 - fraction)
                        second.volume = gain * fraction
                    }), in: 0...1)
                }
            }
            .navigationTitle("双播放器音量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}
#endif

extension View {
    @ViewBuilder func dualPlaylistMenu(_ play: @escaping () -> Void) -> some View {
        #if os(iOS)
        appContextMenu("播放歌单", enabled: DualPlayback.shared.enabled) {
            Button("使用主播放器播放") { DualPlayback.shared.play(on: DualPlayback.shared.main, action: play) }
            Button("使用副播放器播放") { DualPlayback.shared.play(on: DualPlayback.shared.auxiliary, action: play) }
        }
        #else
        self
        #endif
    }
}
