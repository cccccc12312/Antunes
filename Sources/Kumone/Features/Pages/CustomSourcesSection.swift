import SwiftUI
import UniformTypeIdentifiers

/// 挂在设置页根视图上的自定义音源弹窗/文件选择器状态（避免 Section 重绘时关闭弹窗）。
@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var showsLinkPrompt = false
    @Published var link = ""
    @Published var isImporting = false
    @Published var importError: String?
    @Published var pendingDeletion: CustomSource?

    static let scriptContentTypes: [UTType] = [.item, .data, .javaScript, .plainText]

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where urls.count == 1:
            importFile(urls[0])
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { importError = error.localizedDescription }
        }
    }

    nonisolated private static func readSecurityScopedFile(_ url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var coordError: NSError?
        var fileData: Data?
        var readError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { coordinatedURL in
            do {
                fileData = try Data(contentsOf: coordinatedURL)
            } catch {
                readError = error
            }
        }
        if let fileData { return fileData }
        if let direct = try? Data(contentsOf: url) { return direct }
        throw readError ?? coordError ?? CocoaError(.fileReadUnknown)
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候", bundle: AppLanguage.bundle))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for url in urls {
                do {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try Self.readSecurityScopedFile(url)
                    }.value
                    _ = try await CustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent)
                    imported += 1
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                ToastCenter.shared.show(String(localized: "已导入 \(imported) 个音源", bundle: AppLanguage.bundle))
            } else {
                importError = String(localized: "已导入 \(imported) 个音源，\(failures.count) 个失败：", bundle: AppLanguage.bundle) + "\n" + failures.joined(separator: "\n")
            }
        }
    }

    func importFile(_ url: URL) {
        run {
            let data = try await Task.detached(priority: .userInitiated) {
                try Self.readSecurityScopedFile(url)
            }.value
            return try await CustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent)
        }
    }

    func importLink(_ address: String) {
        run { try await CustomSourceStore.shared.importOnline(address) }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CustomSource) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候", bundle: AppLanguage.bundle))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                if case .failed(let message) = CustomSourceStore.shared.statuses[source.id] {
                    importError = String(localized: "已导入「\(source.name)」，但加载失败：\(message)", bundle: AppLanguage.bundle)
                } else {
                    ToastCenter.shared.show(String(localized: "已导入「\(source.name)」", bundle: AppLanguage.bundle))
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// 设置 → 自定义音源（1:1 复刻 Coda：列表 + 状态绿点 + 延迟毫秒 + 5 项操作 + 免责声明）。
struct CustomSourcesSection: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @SceneStorage("settings.sourcesExpanded") private var expanded = false
    @ObservedObject var presentation: CustomSourcesPresentation
    @EnvironmentObject private var fileImporter: FilePicker
    @Environment(\.openURL) private var openURL
    #if os(iOS)
    @Environment(\.editMode) private var editMode
    private var isReordering: Bool { editMode?.wrappedValue.isEditing == true }
    private func setReordering(_ on: Bool) {
        withAnimation {
            editMode?.wrappedValue = on ? .active : .inactive
        }
    }
    #else
    private let isReordering = false
    #endif

    var body: some View {
        Section {
            if store.sources.count >= 3 && !isReordering {
                Button { withAnimation { expanded.toggle() } } label: {
                    HStack {
                        Text("已导入 \(store.sources.count) 个音源")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                }
                .buttonStyle(.plain)
            }
            if store.sources.count < 3 || expanded || isReordering {
                ForEach(store.sources) { source in
                    row(source)
                }
                #if os(iOS)
                .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                #endif
                .onDelete { offsets in
                    offsets.map { store.sources[$0] }.forEach { store.remove($0.id) }
                }
            }
            if store.hasEnabledSources {
                Button { store.measureLatencies() } label: {
                    actionLabel(store.isMeasuringLatency ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer")
                }
                .tint(Theme.accent)
                .disabled(store.isMeasuringLatency)
            }
            Button {
                fileImporter.present(CustomSourcesPresentation.scriptContentTypes, asCopy: true, allowsMultipleSelection: true) { result in
                    presentation.importFiles(result)
                }
            } label: {
                actionLabel("从文件导入", systemImage: "doc.badge.plus")
            }
            .tint(Theme.accent)
            Button {
                presentation.link = ""
                presentation.showsLinkPrompt = true
            } label: {
                actionLabel("从链接导入", systemImage: "link.badge.plus")
            }
            .tint(Theme.accent)
            if presentation.isImporting { ProgressView("正在导入音源…") }
        } header: {
            HStack {
                Text("自定义音源")
                #if os(iOS)
                Spacer()
                if store.sources.count > 1 || isReordering {
                    Button(isReordering ? "完成" : "排序") { setReordering(!isReordering) }
                        .font(.caption.weight(.semibold))
                        .textCase(nil)
                }
                #endif
            }
        } footer: {
            Text("Antunes 不提供、也不推荐任何音源，导入的脚本及其访问的服务由你自行选择并承担责任，请遵守所在地法律法规。下载内容仅供个人学习和欣赏，请勿传播。")
        }
        .disabled(presentation.isImporting)
        .task { await store.loadEnabled() }
        #if os(iOS)
        .onChange(of: store.sources.count) { count in
            if count < 2, isReordering { setReordering(false) }
        }
        #endif
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func row(_ source: CustomSource) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { source.isEnabled }, set: { store.setEnabled(source.id, $0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        availabilityDot(source)
                        Text(source.name)
                            .font(.body.weight(.medium))
                        latency(source)
                    }
                    if let detail = Self.detail(source) {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    status(source)
                }
            }
            .tint(Theme.accent)
            if let notice = store.updateNotices[source.id] {
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.log)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                    if let url = notice.url {
                        Button("查看更新") { openURL(url) }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .appContextMenu("音源操作", enabled: !isReordering) {
            Button {
                Task { await store.reload(source.id) }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            if source.isEnabled {
                Button {
                    store.measureLatency(source.id)
                } label: {
                    Label("检测延迟", systemImage: "speedometer")
                }
            }
            if let address = source.sourceURL {
                Button {
                    presentation.importLink(address)
                } label: {
                    Label("重新下载", systemImage: "arrow.down.circle")
                }
            }
            if let index = store.sources.firstIndex(of: source) {
                if index > 0 {
                    Button {
                        store.move(fromOffsets: [index], toOffset: index - 1)
                    } label: {
                        Label("上移", systemImage: "arrow.up")
                    }
                }
                if index < store.sources.count - 1 {
                    Button {
                        store.move(fromOffsets: [index], toOffset: index + 2)
                    } label: {
                        Label("下移", systemImage: "arrow.down")
                    }
                }
            }
            Divider()
            Button(role: .destructive) {
                presentation.pendingDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func availabilityDot(_ source: CustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let color: Color = {
            guard source.isEnabled else { return .gray }
            switch status {
            case .ready: return .green
            case .failed: return .red
            case .loading, .idle: return .gray
            }
        }()
        return Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    @ViewBuilder
    private func latency(_ source: CustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
        case .measured(let milliseconds):
            Text(verbatim: "\(milliseconds) ms")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
        case .failed:
            Text("检测失败")
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize()
        case nil:
            EmptyView()
        }
    }

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    private func latencyFailure(_ source: CustomSource) -> String? {
        if case .failed(let message) = store.latencies[source.id] { return message }
        return nil
    }

    @ViewBuilder
    private func status(_ source: CustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = latencyFailure(source) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    static func detail(_ source: CustomSource) -> String? {
        let version = source.version.trimmingCharacters(in: .whitespaces)
        let versionText = version.isEmpty ? nil
            : (version.first.map { $0 == "v" || $0 == "V" } == true ? version : "v\(version)")
        let parts = [versionText, source.author.isEmpty ? nil : source.author].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = [
        "wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我",
        "mg": "咪咕", "qs": "汽水", "qsvip": "汽水",
    ]

    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let order = ["wy", "tx", "kg", "kw", "mg", "qs", "qsvip"]
        var names: [String] = []
        for key in order where capabilities[key] != nil {
            if let label = platformNames[key], !names.contains(label) {
                names.append(label)
            }
        }
        for key in capabilities.keys.sorted() where !order.contains(key) {
            if !key.isEmpty, !names.contains(key) { names.append(key) }
        }
        let best = CustomSourceResolver.tokenOrder.last { token in capabilities.values.contains { $0.contains(token) } }
        return names.joined(separator: "、") + (best.map { " · 最高 \($0)" } ?? "")
    }
}

struct CustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CustomSourcesPresentation

    func body(content: Content) -> some View {
        content
            .alert("从链接导入", isPresented: $presentation.showsLinkPrompt) {
                TextField("https://", text: $presentation.link)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("导入") { presentation.importLink(presentation.link) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("输入音源脚本的下载地址")
            }
            .alert("导入失败", isPresented: Binding(get: { presentation.importError != nil },
                                                set: { if !$0 { presentation.importError = nil } })) {
                Button("好", role: .cancel) { presentation.importError = nil }
            } message: {
                Text(presentation.importError ?? "")
            }
            .alert("删除音源？", isPresented: Binding(get: { presentation.pendingDeletion != nil },
                                                 set: { if !$0 { presentation.pendingDeletion = nil } }),
                   presenting: presentation.pendingDeletion) { source in
                Button("删除", role: .destructive) { CustomSourceStore.shared.remove(source.id) }
                Button("取消", role: .cancel) {}
            } message: { source in
                Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
            }
    }
}
