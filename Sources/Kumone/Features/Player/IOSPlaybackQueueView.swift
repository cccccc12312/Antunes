import SwiftUI

#if os(iOS)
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
                .presentationDetents([.fraction(0.78), .large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
        } else {
            content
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
            HStack(spacing: 16) {
                Text("播放列表").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if isSelecting {
                    Button("取消") { exitSelection() }
                        .accessibilityLabel("取消选择")
                } else {
                    Button("选择") {
                        selectedIDs.removeAll()
                        isSelecting = true
                    }
                    .disabled(player.isFMMode || selectable.isEmpty)
                    .accessibilityLabel("选择歌曲")
                    Button("清空", role: .destructive) { showClearConfirm = true }
                        .disabled(player.isFMMode || selectable.isEmpty)
                        .accessibilityLabel("清空播放列表")
                    Button("完成") { dismiss() }
                }
            }
            .padding(.top, 22)
            .padding(.bottom, 10)
            .padding(.horizontal, 20)

            // 数量和播放模式固定在顶部（在 ScrollView 之外），列表滚动时不跟着走。
            // 选择模式下这一行换成全选与删除所选。
            HStack {
                Text(isSelecting ? "已选 \(selectedCount) 首" : "\(entries.count) 首歌曲")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if isSelecting {
                    Button(allSelected ? "取消全选" : "全选") {
                        selectedIDs = allSelected ? [] : Set(selectable.map(\.id))
                    }
                    .disabled(selectable.isEmpty)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(allSelected ? "取消全选" : "全选")
                    Button("删除所选 (\(selectedCount))", role: .destructive) {
                        player.removePlaylistEntries(entries.filter { selectedIDs.contains($0.id) })
                        exitSelection()
                    }
                    .disabled(selectedCount == 0)
                    .accessibilityLabel("删除所选歌曲")
                    .accessibilityValue(Text("\(selectedCount) 首"))
                } else {
                    Menu {
                        modeOption("随机播放", .shuffle)
                        modeOption("列表循环", .loopAll)
                        modeOption("单曲循环", .loopOne)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: playbackModeSymbol)
                                .font(.system(size: 13, weight: .semibold))
                            Text(playbackMode)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    .disabled(player.isFMMode)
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
                            LocateGlyph(size: 20, color: Theme.accent)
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
                                             : (isSelected ? Theme.accent : Color.secondary))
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
