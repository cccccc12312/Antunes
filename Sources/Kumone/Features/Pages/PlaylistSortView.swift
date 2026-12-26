import SwiftUI

#if os(iOS)

/// 「歌单排序」页（iOS 版，对齐安卓端那张面板）：序号 + 名称 + 上下箭头，
/// 底部一条「恢复服务端顺序」。改动即时写入 `PlaylistOrderStore`。
struct PlaylistSortView: View {
    let platform: String
    let items: [NamedPlaylist]
    /// 面板右上角的「新建歌单」（对齐安卓端排序面板标题栏的 ＋）。传 nil 则不显示。
    var onCreate: (() -> Void)? = nil
    /// 删除歌单回调；传 nil 则不显示删除入口。
    var onDelete: (@MainActor (NamedPlaylist) async throws -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var ordered: [NamedPlaylist] = []
    @State private var pendingDelete: NamedPlaylist?
    @State private var deletingID: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(ordered.enumerated()), id: \.element.id) { index, playlist in
                        let deletable = onDelete != nil && playlist.canDelete
                        let isDeleting = deletingID == playlist.id
                        HStack(spacing: 10) {
                            Text("\(index + 1)")
                                .font(.system(size: 13))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 20, alignment: .center)
                            CachedAsyncImage(url: playlist.coverURL, animated: false)
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(playlist.name).font(.system(size: 14)).lineLimit(1)
                                Text(playlist.subtitle ?? "\(playlist.trackCount) 首 · \(playlist.source ?? "自建")").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            HStack(spacing: 6) {
                                Button { move(index, index - 1) } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 13, weight: .semibold))
                                        .frame(width: 32, height: 32)
                                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(index == 0 || deletingID != nil)
                                .opacity(index == 0 ? 0.28 : 1)
                                .accessibilityLabel("上移")
                                Button { move(index, index + 1) } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 13, weight: .semibold))
                                        .frame(width: 32, height: 32)
                                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .disabled(index == ordered.count - 1 || deletingID != nil)
                                .opacity(index == ordered.count - 1 ? 0.28 : 1)
                                .accessibilityLabel("下移")
                                if onDelete != nil {
                                    Button(role: .destructive) {
                                        pendingDelete = playlist
                                    } label: {
                                        Group {
                                            if isDeleting {
                                                ProgressView().controlSize(.mini)
                                            } else {
                                                Image(systemName: "trash")
                                                    .font(.system(size: 13, weight: .semibold))
                                            }
                                        }
                                        .foregroundStyle(deletable ? Color.red : Color.secondary)
                                        .frame(width: 32, height: 32)
                                        .background(
                                            (deletable ? Color.red.opacity(0.12) : Color(.tertiarySystemFill)),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!deletable || deletingID != nil)
                                    .opacity(deletable ? 1 : 0.28)
                                    .accessibilityLabel("删除歌单")
                                }
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if deletable {
                                Button(role: .destructive) {
                                    pendingDelete = playlist
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                .disabled(deletingID != nil)
                            }
                        }
                    }
                } footer: {
                    if onDelete != nil {
                        Text("用箭头调整顺序，改完点「完成」。排序只改本机显示顺序，不会动官方歌单；删除会同步移除对应自建歌单。")
                    } else {
                        Text("用箭头调整顺序，改完点「完成」。只改本机显示顺序，不会动官方歌单。")
                    }
                }
                Section {
                    Button(role: .destructive) {
                        let shown = Set(items.map(\.id))
                        PlaylistOrderStore.setOrder(PlaylistOrderStore.order(for: platform).filter { !shown.contains($0) }, for: platform)
                        ordered = items
                    } label: {
                        Text("恢复服务端顺序")
                    }
                    .disabled(deletingID != nil)
                }
            }
            .navigationTitle("歌单排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if let onCreate {
                        Button {
                            onCreate()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .accessibilityLabel("新建歌单")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog(
                "确认删除歌单？",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingDelete {
                    Button("删除「\(target.name)」", role: .destructive) {
                        performDelete(target)
                    }
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                if let target = pendingDelete {
                    Text("删除「\(target.name)」后将无法恢复。")
                }
            }
            .onAppear { refreshItems() }
            .onChange(of: items) { _ in refreshItems() }
        }
    }

    private func refreshItems() {
        ordered = PlaylistOrderStore.ordered(items, platform: platform, key: \.id)
    }

    private func move(_ from: Int, _ to: Int) {
        guard to >= 0, to < ordered.count, from != to else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            ordered.swapAt(from, to)
        }
        let ids = ordered.map(\.id)
        let shown = Set(ids)
        PlaylistOrderStore.setOrder(ids + PlaylistOrderStore.order(for: platform).filter { !shown.contains($0) }, for: platform)
    }

    private func performDelete(_ target: NamedPlaylist) {
        guard let onDelete, deletingID == nil else { return }
        pendingDelete = nil
        deletingID = target.id
        Task {
            defer { deletingID = nil }
            do {
                try await onDelete(target)
                withAnimation(.easeInOut(duration: 0.2)) {
                    ordered.removeAll { $0.id == target.id }
                }
                PlaylistOrderStore.setOrder(
                    PlaylistOrderStore.order(for: platform).filter { $0 != target.id },
                    for: platform
                )
                ToastCenter.shared.show("歌单已删除")
            } catch {
                ToastCenter.shared.show("删除歌单失败：\(error.localizedDescription)")
            }
        }
    }
}

struct NamedPlaylist: Identifiable, Hashable {
    let id: String
    let name: String
    let trackCount: Int
    var source: String? = nil
    var subtitle: String? = nil
    /// 同「我的」页一致的已处理封面地址；无封面时由两处的图片组件使用同一个占位。
    var coverURL: URL? = nil
    /// 是否允许在「歌单排序」面板中直接删除（仅当前账号自建歌单与本地聚合歌单为 true）。
    var canDelete: Bool = false
}

#endif
