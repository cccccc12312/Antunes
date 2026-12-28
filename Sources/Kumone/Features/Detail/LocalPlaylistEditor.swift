#if os(iOS)
import SwiftUI
import PhotosUI

struct LocalPlaylistEditor: View {
    let playlist: LocalPlaylist
    var onDeleted: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var summary: String
    @State private var jpeg: Data?
    @State private var inCreated: Bool
    @State private var selection: PhotosPickerItem?
    @State private var message = ""
    @State private var confirmDeletion = false
    @AppStorage("libraryShowsCreatedPlaylists") private var showsCreated = true

    init(playlist: LocalPlaylist, onDeleted: (() -> Void)? = nil) {
        self.playlist = playlist
        self.onDeleted = onDeleted
        _name = State(initialValue: playlist.name)
        _summary = State(initialValue: playlist.description)
        _jpeg = State(initialValue: playlist.coverJPEG)
        _inCreated = State(initialValue: playlist.inCreated == true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 16) {
                        Group {
                            if let jpeg, let image = UIImage(data: jpeg) {
                                Image(uiImage: image).resizable().scaledToFill()
                            } else {
                                CachedAsyncImage(url: playlist.automaticCoverURL, animated: false)
                            }
                        }
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        PhotosPicker(selection: $selection, matching: .images) {
                            Text("更换封面")
                        }.buttonStyle(.borderless)
                        if selection != nil { ProgressView() }
                        else if jpeg != nil {
                            Button("恢复默认") { jpeg = nil }.buttonStyle(.borderless)
                        }
                    }
                    TextField("歌单名称", text: $name)
                }
                Section("歌单简介") {
                    TextField("添加歌单简介", text: $summary, axis: .vertical).lineLimit(3...8)
                }
                Section {
                    Toggle("移到创建的歌单", isOn: $inCreated)
                } footer: {
                    Text(inCreated && !showsCreated
                         ? "创建的歌单已隐藏。开启展示后生效，期间仍可从本地聚合访问。"
                         : "移入后可与其他歌单一起排序。关闭开关即可移回本地聚合。")
                }
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
                Section {
                    Button("删除歌单", role: .destructive) { confirmDeletion = true }
                }
            }
            .navigationTitle("歌单编辑")
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("确认删除歌单？", isPresented: $confirmDeletion, titleVisibility: .visible) {
                Button("确认删除", role: .destructive) {
                    guard LocalPlaylistStore.shared.deletePlaylist(id: playlist.id) else {
                        message = "删除歌单失败。"
                        return
                    }
                    onDeleted?()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后也会通过 iCloud 从其他设备同步移除。")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do {
                            try LocalPlaylistStore.shared.updateDetails(id: playlist.id, name: name,
                                description: summary, jpeg: jpeg, inCreated: inCreated)
                            dismiss()
                        } catch { message = "保存失败，请检查歌单和存储空间。" }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selection != nil)
                }
            }
            .task(id: selection) {
                guard let item = selection else { return }
                defer { if selection == item { selection = nil } }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let image = try await Task.detached(priority: .userInitiated) {
                        try PlaylistDescriptionSheet.squareJPEG(data)
                    }.value
                    try Task.checkCancellation()
                    jpeg = image
                    message = ""
                } catch {
                    if !Task.isCancelled { message = "无法读取封面，请换一张照片。" }
                }
            }
        }
    }
}
#endif
