import SwiftUI

@MainActor
/// 文件大小展示：与 Coda 的 storage 页一致，逐级到 TB。
private func format(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useMB, .useGB]
    return formatter.string(fromByteCount: max(0, bytes))
}

struct StorageSpaceView: View {
    let onManageDownloads: () -> Void
    @StateObject private var model = StorageSpaceModel()
    @EnvironmentObject private var settings: SettingsManager
    @EnvironmentObject private var account: AccountStore
    @State private var lyricBytes: Int64 = 0
    @State private var isClearingLyrics = false
    #if os(iOS)
    @State private var confirmMusicClear = false
    #endif
    #if os(iOS)
    @State private var automaticLimitMB: Int?
    #endif
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    if let capacity = model.snapshot?.device {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(deviceName).font(.headline)
                                Spacer()
                                capacityText(capacity)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(deviceName).font(.headline)
                                capacityText(capacity)
                            }
                        }
                        StorageCapacityBar(capacity: capacity, appBytes: model.snapshot?.appBytes ?? 0)
                    } else if model.isLoading {
                        HStack { ProgressView(); Text("正在计算存储空间…").foregroundStyle(.secondary) }
                    } else {
                        Text("暂时无法读取设备容量").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }

            Section {
                LabeledContent(model.snapshot?.partial == true ? String(localized: "已统计的 Antunes 占用", bundle: AppLanguage.bundle) : String(localized: "Antunes 占用", bundle: AppLanguage.bundle)) {
                    Text(model.snapshot.map { format($0.appBytes) } ?? "—")
                        .font(.body.weight(.semibold)).monospacedDigit()
                }
            }

            Section {
                usageRow("图片缓存", icon: "photo.on.rectangle", category: .imageCache)
                Button(role: .destructive) { Task { await model.clear(.imageCache) } } label: {
                    HStack {
                        Text("清除图片缓存")
                        if model.clearingCategory == .imageCache { Spacer(); ProgressView().controlSize(.small) }
                    }
                }
                    .disabled(busy || (model.snapshot?[.imageCache] ?? 0) == 0)
            } footer: {
                Text("清除后保留已下载歌曲的封面。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                usageRow("歌曲缓存", icon: "music.note", category: .musicCache)
                #if os(macOS)
                Picker("上限", selection: $settings.audioCacheLimit) {
                    Text("512 MB").tag(Int64(512) << 20)
                    Text("2 GB").tag(Int64(2) << 30)
                    Text("8 GB").tag(Int64(8) << 30)
                    Text("不限").tag(Int64(0))
                }
                #else
                if let bytes = model.snapshot?.customAudioBytes, bytes > 0 {
                    LabeledContent("其中：自定义音源音频与索引") {
                        Text(format(bytes)).foregroundStyle(.secondary)
                    }
                }
                Toggle("歌曲缓存", isOn: $settings.enableAudioCache)
                if settings.enableAudioCache {
                    Picker("上限", selection: cacheLimitSelection) {
                        if let automaticLimitMB {
                            Text("自动（\(format(Int64(automaticLimitMB) * 1_000_000))）").tag(0)
                        } else {
                            Text("自动").tag(0)
                        }
                        ForEach(manualCacheLimitsMB, id: \.self) { megabytes in
                            Text(format(Int64(megabytes) * 1_000_000)).tag(megabytes)
                        }
                    }
                }
                #endif
                Button(role: .destructive) {
                    #if os(iOS)
                    confirmMusicClear = true
                    #else
                    Task { await model.clear(.musicCache) }
                    #endif
                } label: {
                    HStack {
                        Text("清除歌曲缓存")
                        if model.clearingCategory == .musicCache { Spacer(); ProgressView().controlSize(.small) }
                    }
                }
                    .disabled(busy || (model.snapshot?[.musicCache] ?? 0) == 0)
                    #if os(iOS)
                    .confirmationDialog("清除歌曲缓存", isPresented: $confirmMusicClear, titleVisibility: .visible) {
                        Button("确认清除", role: .destructive) { Task { await model.clear(.musicCache) } }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("清除在线播放缓存、自定义音源音频和索引。正在使用的音频可能暂时保留，不影响已下载歌曲、歌词或账号。")
                    }
                    #endif
            } footer: {
                Group {
                    #if os(iOS)
                    Text("包括在线播放缓存、自定义音源音频与索引，不含已下载音乐。清除时会保留正在使用的音频。")
                    #else
                    Text("暂存最近播放的歌曲，不含已下载音乐。")
                    #endif
                }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                LabeledContent("歌词/评论缓存") {
                    Text(lyricBytes > 0 ? ByteCountFormatter.string(fromByteCount: lyricBytes, countStyle: .file) : String(localized: "无", bundle: AppLanguage.bundle))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Button(role: .destructive) {
                    Task {
                        guard !isClearingLyrics else { return }
                        isClearingLyrics = true
                        defer { isClearingLyrics = false }
                        await updateLyricCache(clear: true)
                    }
                } label: {
                    Text("清除歌词/评论缓存")
                }
                .disabled(lyricBytes == 0 || isClearingLyrics)
            } footer: {
                Text("歌词与评论缓存保存在本地，清除后需要联网重新获取。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                Button(action: onManageDownloads) {
                    HStack {
                        Label("已下载", systemImage: "arrow.down.circle")
                        Spacer()
                        Text(size(.downloads)).foregroundStyle(.secondary).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } footer: {
                if let other = model.snapshot?.otherAccountDownloads, other > 0 {
                    Text("其他账号的下载占用 \(format(other))。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section {
                usageRow("应用数据", icon: "internaldrive", category: .appData)
                if let details = model.snapshot?.appDataDetails, !details.isEmpty {
                    DisclosureGroup("查看占用明细") {
                        ForEach(details.keys.sorted(), id: \.self) { key in
                            LabeledContent(key) { Text(format(details[key] ?? 0)) }
                        }
                    }
                }
            } footer: {
                Text("含应用本体、账号资料及未单列的文件。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let message = model.message ?? (model.snapshot?.partial == true ? String(localized: "部分存储信息不可用", bundle: AppLanguage.bundle) : nil) {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently) }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("存储空间")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: scenePhase) {
            if scenePhase == .active, !model.isClearing {
                await model.reload()
            }
        }
        .task(id: account.offlineScope) {
            lyricBytes = 0
            await updateLyricCache()
        }
        #if os(macOS)
        .onChange(of: settings.audioCacheLimit) { _, _ in
            Task { await model.reload() }
        }
        #else
        .task(id: [settings.enableAudioCache ? (settings.audioCacheAutomatic ? -1 : settings.audioCacheSizeMB) : 0]) {
            guard settings.enableAudioCache else { await DownloadManager.shared.refreshCachedTracks(); return }
            let limit = await settings.effectiveAudioCacheSizeMB(refresh: true)
            automaticLimitMB = settings.audioCacheAutomatic ? limit : nil
            try? await AudioCache.shared.enforce(maximumSizeMB: limit)
            await DownloadManager.shared.refreshCachedTracks()
            await model.reload()
        }
        #endif
    }

    private func updateLyricCache(clear: Bool = false) async {
        guard let scope = account.offlineScope else { return }
        do {
            let stored = try await OfflineStore.shared.metadataTrackIDs()
            guard scope == account.offlineScope, !Task.isCancelled else { return }
            let pending = DownloadManager.shared.jobs.filter { $0.accountScope == scope && !$0.owners.isEmpty }
            let protectedIDs = stored[scope, default: []].union(pending.map(\.track.id))
            if clear {
                try await OfflineMetadataStore.shared.clearLyrics(scope: scope, excluding: protectedIDs)
            }
            let bytes = await OfflineMetadataStore.shared.lyricsBytes(scope: scope, excluding: protectedIDs)
            guard scope == account.offlineScope, !Task.isCancelled else { return }
            lyricBytes = bytes
        } catch {
            if clear && scope == account.offlineScope {
                ToastCenter.shared.show(String(localized: "歌词/评论缓存清除失败", bundle: AppLanguage.bundle))
            }
        }
    }

    private var busy: Bool { model.isLoading || model.isClearing }
    #if os(iOS)
    /// Tag 0 is the automatic limit; the rest are megabytes.
    private var cacheLimitSelection: Binding<Int> {
        Binding(get: { settings.audioCacheAutomatic ? 0 : settings.audioCacheSizeMB },
                set: { value in
                    if value == 0 { settings.audioCacheAutomatic = true }
                    else { settings.audioCacheAutomatic = false; settings.audioCacheSizeMB = value }
                })
    }
    private var manualCacheLimitsMB: [Int] {
        var sizes = [500, 1_000, 2_000, 5_000, 10_000]
        // A size chosen on the old slider stays selectable until it is changed.
        if !settings.audioCacheAutomatic, !sizes.contains(settings.audioCacheSizeMB) {
            sizes.append(settings.audioCacheSizeMB)
            sizes.sort()
        }
        return sizes
    }
    #endif
    private var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }
    private func size(_ category: StorageCategory) -> String {
        guard let snapshot = model.snapshot, !snapshot.unavailableCategories.contains(category) else { return "—" }
        return CacheUsage.formatted(snapshot[category])
    }
    private func capacityText(_ capacity: DeviceStorageCapacity) -> some View {
        Text("已用 \(CacheUsage.formatted(capacity.used))，共 \(CacheUsage.formatted(capacity.total))")
            .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
    }
    private func usageRow(_ title: LocalizedStringKey, icon: String, category: StorageCategory) -> some View {
        LabeledContent {
            Text(size(category)).monospacedDigit().foregroundStyle(.secondary)
        } label: { Label(title, systemImage: icon) }
    }
}
