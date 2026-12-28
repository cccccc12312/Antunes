import SwiftUI

#if os(iOS)
private struct EditRepeatCountKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var editRepeatCount: () -> Void {
        get { self[EditRepeatCountKey.self] }
        set { self[EditRepeatCountKey.self] = newValue }
    }
}

// 由常驻页面呈现输入框，让系统菜单和自制玻璃菜单都能先行关闭。
struct RepeatCountPresenter: ViewModifier {
    @EnvironmentObject private var player: PlayerService
    @State private var showing = false
    @State private var input = ""
    @State private var trackID: Int?

    func body(content: Content) -> some View {
        content
            .environment(\.editRepeatCount, {
                trackID = player.currentTrack?.id
                input = player.repeatPassesLeft > 0 ? String(player.repeatPassesLeft) : ""
                showing = true
            })
            .alert("单曲循环次数", isPresented: $showing) {
                TextField("输入正整数", text: $input).keyboardType(.numberPad)
                Button("取消", role: .cancel) {}
                Button("确定") {
                    guard let count = Int(input), count > 0, let trackID, trackID == player.currentTrack?.id else { return }
                    player.applyPlaybackMode(.loopOne, passes: count)
                }
                .disabled((Int(input) ?? 0) <= 0 || trackID != player.currentTrack?.id)
            } message: {
                Text("包含当前这一遍，播完后恢复列表循环。选择「单曲循环」可无限循环。")
            }
    }
}

struct RepeatCountButton: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.editRepeatCount) private var edit

    var body: some View {
        Button(action: edit) {
            if player.repeatPassesLeft > 0 {
                Label("单曲循环次数 · 剩余 \(player.repeatPassesLeft) 遍", systemImage: "number")
            } else {
                Label("单曲循环次数", systemImage: "number")
            }
        }
        .disabled(player.isFMMode || player.isStyleRadioMode || player.currentTrack == nil)
    }
}

struct QueuePlaylistButton: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.openDestination) private var openDestination
    var close: () -> Void = {}

    var body: some View {
        if let origin = player.playlistOrigin, !player.isFMMode, !player.isStyleRadioMode, !player.playbackList.isEmpty {
            Button {
                let track = player.currentTrack
                let platform = track.map { CrossPlatformTrackMatcher.originPlatform(for: $0) }
                close()
                openDestination(.queuePlaylist(origin.target, track?.id, platform, UUID()))
            } label: {
                Text(verbatim: origin.label)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("打开来源歌单并定位正在播放的歌曲")
        }
    }
}

// 目标页使用独立的导航标识。未找到当前歌曲时保持新页面的初始位置。
struct QueuePlaylistPage: View {
    let target: QueuePlaylistOrigin.Target
    let trackID: Int?
    let platform: MusicPlatform?
    @State private var located = false

    var body: some View {
        ScrollViewReader { proxy in
            page.environment(\.queuePlaylistLocator, locator(proxy))
        }
    }

    private func locator(_ proxy: ScrollViewProxy) -> QueuePlaylistLocator? {
        guard !located, let trackID else { return nil }
        return QueuePlaylistLocator(trackID: trackID, platform: platform) { entryID in
            guard !located else { return }
            located = true
            if let entryID { proxy.scrollTo(entryID, anchor: .center) }
            else { proxy.scrollTo(trackID, anchor: .center) }
        }
    }

    @ViewBuilder private var page: some View {
        switch target {
        case .playlist(let id, let platform, let chart, let radar, let liked, let owner):
            PlaylistDetailView(playlistID: id, isLikedList: liked, recommendationContext: radar ? .radar : nil,
                               openedFromChart: chart, sourcePlatform: platform, otherOwner: owner)
        case .qq(let playlist, let publicRead, let accountID, let ownerName):
            if let accountID {
                QQPlaylistDetailView(playlist: playlist,
                    credentialsOverride: QQMusicAuth.shared.savedPlaybackAccounts().first { $0.id == accountID }?.credentials ?? [:],
                    accountUinOverride: accountID, ownerNameOverride: ownerName, publicRead: publicRead)
            } else {
                QQPlaylistDetailView(playlist: playlist, publicRead: publicRead)
            }
        case .local(let id): LocalPlaylistDetailView(playlistID: id)
        case .liked: AllPlatformLikedView()
        }
    }
}

struct IOSPlaybackQueueView: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var toasts: ToastCenter
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isSelecting = false
    @State private var selectedIDs: Set<PlaybackQueuePlan.ListEntry.ID> = []
    @State private var showClearConfirm = false

    var body: some View {
        if #available(iOS 16.4, *) {
            content
                .modifier(RepeatCountPresenter())
                .modifier(ReadableGlassSheet())
                .presentationDetents([.fraction(0.78), .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        } else {
            content
                .modifier(RepeatCountPresenter())
                .modifier(ReadableGlassSheet())
                .presentationDetents([.fraction(0.78), .large])
                .presentationDragIndicator(.visible)
        }
    }

    private var content: some View {
        let entries = player.playbackList
        let selectable = entries.filter { !$0.isCurrent }
        let selectedCount = selectable.filter { selectedIDs.contains($0.id) }.count
        let allSelected = !selectable.isEmpty && selectedCount == selectable.count
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("播放列表").font(.headline).fixedSize().accessibilityAddTraits(.isHeader)
                QueuePlaylistButton { dismiss() }
                Spacer()
                if isSelecting {
                    Button { exitSelection() } label: {
                        plainLabel("取消", enabled: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消选择")
                } else {
                    let canManage = !player.isFMMode && !selectable.isEmpty
                    Button {
                        selectedIDs.removeAll()
                        isSelecting = true
                    } label: {
                        plainLabel("选择", enabled: canManage)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canManage)
                    .accessibilityLabel("选择歌曲")
                    Button(role: .destructive) { showClearConfirm = true } label: {
                        plainLabel("清空", enabled: canManage, destructive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canManage)
                    .accessibilityLabel("清空播放列表")
                    Button { dismiss() } label: {
                        plainLabel("完成", enabled: true, semibold: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("完成")
                }
            }
            .padding(.top, 22)
            .padding(.bottom, 10)
            .padding(.horizontal, 20)

            // 数量和播放模式固定在顶部（在 ScrollView 之外），列表滚动时不跟着走。
            // 选择模式下这一行换成全选与删除所选。
            HStack(spacing: 8) {
                Text(isSelecting ? "已选 \(selectedCount) 首" : "\(entries.count) 首歌曲")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if isSelecting {
                    Button {
                        selectedIDs = allSelected ? [] : Set(selectable.map(\.id))
                    } label: {
                        plainLabel(allSelected ? "取消全选" : "全选", enabled: !selectable.isEmpty)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectable.isEmpty)
                    .accessibilityLabel(allSelected ? "取消全选" : "全选")
                    Button(role: .destructive) {
                        player.removePlaylistEntries(entries.filter { selectedIDs.contains($0.id) })
                        exitSelection()
                    } label: {
                        plainLabel("删除所选 (\(selectedCount))", enabled: selectedCount > 0, destructive: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedCount == 0)
                    .accessibilityLabel("删除所选歌曲")
                    .accessibilityValue(Text("\(selectedCount) 首"))
                } else {
                    Menu {
                        modeOption("随机播放", .shuffle)
                        modeOption("列表循环", .loopAll)
                        modeOption("单曲循环", .loopOne)
                        RepeatCountButton()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: playbackModeSymbol)
                                .font(.system(size: 13, weight: .semibold))
                            Text(playbackMode)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(player.isFMMode || player.isStyleRadioMode ? Color.secondary.opacity(0.5) : Color.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .disabled(player.isFMMode || player.isStyleRadioMode)
                    .accessibilityLabel("选择播放模式")
                    .accessibilityValue(Text(playbackMode))
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        PlaybackHandoffList()
                        ForEach(entries) { entry in
                            PlaybackQueueRow(entry: entry,
                                             isSelecting: isSelecting,
                                             isSelected: selectedIDs.contains(entry.id)) {
                                toggleSelection(entry)
                            }
                            .id(entry.id)
                        }
                        if entries.isEmpty {
                            Text("播放队列是空的")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 160)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
                .overlay(alignment: .bottomTrailing) {
                    if let current = entries.first(where: \.isCurrent) {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut) {
                                proxy.scrollTo(current.id, anchor: .center)
                            }
                        } label: {
                            LocateGlyph(size: 20, color: .primary)
                                .frame(width: 38, height: 38)
                                .background(.primary.opacity(0.06), in: Circle())
                        }
                        .buttonStyle(.pressable)
                        .accessibilityLabel("定位当前歌曲")
                        .padding(.trailing, 64)
                        .padding(.bottom, 88)
                    }
                }
                .onAppear {
                    guard let current = entries.first(where: \.isCurrent) else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(current.id, anchor: .center)
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            if let toast = toasts.current {
                ToastView(toast: toast).padding(.top, 8)
            }
        }
        .confirmationDialog("清空播放列表？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                player.clearPlaylistKeepingCurrent()
                exitSelection()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只保留正在播放的歌曲，其余全部移除。")
        }
        .onChange(of: entries.map(\.id)) { ids in
            // 列表变化后清掉已经不存在的选中项（比如单行删除之后）。
            selectedIDs.formIntersection(Set(ids))
        }
    }

    /// 顶部按钮用朴素中性文字样式：主色/次要色随深浅色自适应，
    /// 无高亮背景；破坏性操作只保留红色文字，禁用时变淡。
    private func plainLabel(_ title: String, enabled: Bool,
                            destructive: Bool = false, semibold: Bool = false) -> some View {
        Text(title)
            .font(.subheadline.weight(semibold ? .semibold : .medium))
            .foregroundStyle(enabled ? (destructive ? Color.red : Color.primary)
                                     : Color.secondary.opacity(0.5))
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
    }

    private func toggleSelection(_ entry: PlaybackQueuePlan.ListEntry) {
        guard !entry.isCurrent else { return }
        if selectedIDs.contains(entry.id) {
            selectedIDs.remove(entry.id)
        } else {
            selectedIDs.insert(entry.id)
        }
    }

    private func exitSelection() {
        isSelecting = false
        selectedIDs.removeAll()
    }

    private var playbackMode: LocalizedStringKey {
        switch currentMode {
        case .shuffle: return "随机播放"
        case .loopAll: return "列表循环"
        case .loopOne: return "单曲循环"
        }
    }

    private var playbackModeSymbol: String {
        switch currentMode {
        case .shuffle: return "shuffle"
        case .loopAll: return "repeat"
        case .loopOne: return "repeat.1"
        }
    }

    private var currentMode: PlayerService.PlaybackMode {
        if player.shuffleEnabled { return .shuffle }
        switch player.repeatMode {
        case .off, .all: return .loopAll
        case .one: return .loopOne
        }
    }

    @ViewBuilder
    private func modeOption(_ title: LocalizedStringKey, _ mode: PlayerService.PlaybackMode) -> some View {
        Button {
            player.applyPlaybackMode(mode)
        } label: {
            if currentMode == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

private struct PlaybackQueueRow: View {
    let entry: PlaybackQueuePlan.ListEntry
    var isSelecting = false
    var isSelected = false
    var onToggleSelection: () -> Void = {}
    private var track: Track { entry.track }
    @ScaledMetric(relativeTo: .body) private var artworkSize: CGFloat = 44

    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if isSelecting {
                    onToggleSelection()
                } else {
                    player.jumpToPlaylistEntry(entry)
                    dismiss()
                }
            } label: {
                HStack(spacing: 10) {
                    if isSelecting {
                        Image(systemName: entry.isCurrent ? "minus.circle"
                              : (isSelected ? "checkmark.circle.fill" : "circle"))
                            .font(.system(size: 22))
                            .foregroundStyle(entry.isCurrent ? Color.secondary.opacity(0.4)
                                             : (isSelected ? Color.primary : Color.secondary.opacity(0.5)))
                            .accessibilityHidden(true)
                    }
                    CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                        .frame(width: artworkSize, height: artworkSize)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(entry.isCurrent ? Theme.accent : .primary)
                            .lineLimit(1)
                        Text(track.artistNames)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if entry.isCurrent {
                        PlayingIndicator(animating: player.isPlaying)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(entry.isCurrent ? .isSelected : [])
            .accessibilityLabel(isSelecting
                ? (entry.isCurrent ? "\(track.name)，正在播放，不能选择"
                   : "\(track.name)\(isSelected ? "，已选中" : "")")
                : track.name)
            .accessibilityHint(isSelecting && !entry.isCurrent ? "轻点切换选中状态" : "")

            if !entry.isCurrent && !isSelecting {
                Button {
                    player.removePlaylistEntry(entry)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("从队列移除：\(track.name)")
            }
        }
        .padding(.leading, 8)
    }
}
#endif
