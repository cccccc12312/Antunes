#if os(iOS)
import SwiftUI
import PhotosUI
import UIKit
import ImageIO

/// 通用和分主题壁纸共用横竖屏裁剪器。
/// 与安卓端 app.js 的 openWallpaperCrop / bakeWallpaper 是同一套算法：
/// 框按目标方向取屏幕长宽比，图片按 aspectFill 铺满，位移上限 =（显示尺寸×缩放 − 框）/2。
enum WallpaperTarget: String, Identifiable, CaseIterable {
    case portrait, landscape
    var id: String { rawValue }
    var title: String { self == .portrait ? String(localized: "主页竖屏壁纸", bundle: AppLanguage.bundle) : String(localized: "主页横屏壁纸", bundle: AppLanguage.bundle) }
    var storageKey: String { self == .portrait ? "libraryWallpaper" : "libraryWallpaperLandscape" }

    /// 裁剪框比例 = 屏幕长边 / 短边，方向由目标决定，与当前设备朝向无关。
    var ratio: CGFloat {
        let bounds = UIScreen.main.bounds.size
        let long = max(bounds.width, bounds.height)
        let short = min(bounds.width, bounds.height)
        guard short > 0 else { return 1 }
        return self == .portrait ? short / long : long / short
    }
}

struct WallpaperCropView: View {
    let target: WallpaperTarget
    let initialImage: UIImage
    var onDone: (Data?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var source: UIImage?
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var frameSize: CGSize = .zero

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Text("双指缩放、拖动调整，框里就是壁纸显示的范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ZStack {
                    Color.black
                    if let source {
                        let disp = Self.aspectFill(source.size, in: frameSize)
                        Image(uiImage: source)
                            .resizable()
                            .frame(width: disp.width, height: disp.height)
                            .offset(offset)
                            .scaleEffect(scale)
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: frameSize.width, height: frameSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .contentShape(Rectangle())
                .gesture(drag.simultaneously(with: magnify))
                .frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onDone(nil); dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("换一张") { showPicker = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onDone(render())
                        dismiss()
                    }
                    .disabled(source == nil)
                }
            }
            .background(
                GeometryReader { geo in
                    Color.clear.onAppear { layout(in: geo.size) }
                        .onChange(of: geo.size) { new in layout(in: new) }
                }
            )
        }
        .photosPicker(isPresented: $showPicker, selection: $pickerItem, matching: .images)
        .onAppear {
            guard source == nil else { return }
            source = initialImage
        }
        .onChange(of: pickerItem) { item in
            guard let item else { return }
            showPicker = false
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    await MainActor.run {
                        source = Self.downscale(image, maxSide: 2400)
                        scale = 1
                        offset = .zero
                    }
                }
            }
        }
    }

    private func layout(in size: CGSize) {
        let ratio = target.ratio
        let availW = max(120, size.width - 40)
        let availH = max(160, min(size.height * 0.68, 700))
        var w = availW
        var h = w / ratio
        if h > availH { h = availH; w = h * ratio }
        frameSize = CGSize(width: w.rounded(), height: h.rounded())
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = clamp(CGSize(width: baseOffset.width + value.translation.width,
                                      height: baseOffset.height + value.translation.height))
            }
            .onEnded { _ in baseOffset = offset }
    }

    private var magnify: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(4, max(1, baseScale * value))
                offset = clamp(offset)
            }
            .onEnded { _ in baseScale = scale }
    }

    private func clamp(_ point: CGSize) -> CGSize {
        guard let source, frameSize.width > 0 else { return point }
        let disp = Self.aspectFill(source.size, in: frameSize)
        let mx = max(0, (disp.width * scale - frameSize.width) / 2)
        let my = max(0, (disp.height * scale - frameSize.height) / 2)
        return CGSize(width: min(mx, max(-mx, point.width)), height: min(my, max(-my, point.height)))
    }

    /// 与安卓 bakeWallpaper 同一套变换：先平移到“框中心 + 位移”，再按 scale 缩放，图片以中心对齐绘制。
    private func render() -> Data? {
        guard let source, frameSize.width > 0 else { return nil }
        let outW: CGFloat = 1080
        let k = outW / frameSize.width
        let outH = max(1, (frameSize.height * k).rounded())
        let disp = Self.aspectFill(source.size, in: frameSize)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outW, height: outH), format: format)
        let out = renderer.image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: outW / 2 + offset.width * k, y: outH / 2 + offset.height * k)
            c.scaleBy(x: scale * k, y: scale * k)
            source.draw(in: CGRect(x: -disp.width / 2, y: -disp.height / 2, width: disp.width, height: disp.height))
        }
        return out.jpegData(compressionQuality: 0.78)
    }

    /// aspectFill 后的显示尺寸。
    static func aspectFill(_ imageSize: CGSize, in frame: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, frame.width > 0, frame.height > 0 else {
            return CGSize(width: max(frame.width, 1), height: max(frame.height, 1))
        }
        let ratio = max(frame.width / imageSize.width, frame.height / imageSize.height)
        return CGSize(width: imageSize.width * ratio, height: imageSize.height * ratio)
    }

    /// 存 AppStorage 前先压到 2400 长边，避免几十 MB 的原始照片塞进 UserDefaults。
    static func downscale(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxSide else { return image }
        let ratio = maxSide / longest
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct WallpaperSlot: Hashable, Identifiable {
    let dark: Bool
    let landscape: Bool
    var id: String { (landscape ? "l" : "p") + (dark ? "-dark" : "-light") }
    var title: String {
        switch (landscape, dark) {
        case (true, true): return String(localized: "横屏深色壁纸", bundle: AppLanguage.bundle)
        case (true, false): return String(localized: "横屏浅色壁纸", bundle: AppLanguage.bundle)
        case (false, true): return String(localized: "竖屏深色壁纸", bundle: AppLanguage.bundle)
        case (false, false): return String(localized: "竖屏浅色壁纸", bundle: AppLanguage.bundle)
        }
    }
    var alternate: WallpaperSlot { WallpaperSlot(dark: !dark, landscape: landscape) }
    var target: WallpaperTarget { landscape ? .landscape : .portrait }
    static let all = [false, true].flatMap { horizontal in
        [false, true].map { WallpaperSlot(dark: $0, landscape: horizontal) }
    }
}

@MainActor
final class ThemeWallpapers: ObservableObject {
    static let shared = ThemeWallpapers()
    static let limit = 20
    @Published private(set) var active: [WallpaperSlot: Data] = [:]
    @Published private(set) var photos: [URL] = []
    private let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ThemeWallpapers", isDirectory: true)

    private init() {
        for slot in WallpaperSlot.all {
            active[slot] = try? Data(contentsOf: file(slot), options: .mappedIfSafe)
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        photos = files.filter { $0.lastPathComponent.hasPrefix("photo-") && $0.pathExtension == "jpg" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func file(_ slot: WallpaperSlot) -> URL { folder.appendingPathComponent(slot.id + ".jpg") }

    // 只在同一方向内借用另一主题。借用不写入设置，原图更新后会自动跟随。
    func resolved(_ slot: WallpaperSlot) -> WallpaperSlot {
        active[slot] != nil ? slot : slot.alternate
    }

    func apply(_ data: Data?, to slot: WallpaperSlot) throws {
        if let data {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: file(slot), options: .atomic)
        } else {
            try FileManager.default.removeItem(at: file(slot))
        }
        active[slot] = data
    }

    nonisolated static func image(_ data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    func add(_ data: Data) async throws {
        let jpeg = await Task.detached(priority: .userInitiated) {
            guard let image = ThemeWallpapers.image(data, side: 2400) else { return Optional<Data>.none }
            return UIImage(cgImage: image).jpegData(compressionQuality: 0.91)
        }.value
        guard let jpeg, photos.count < Self.limit else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("photo-\(Date().timeIntervalSince1970)-\(UUID().uuidString).jpg")
        try jpeg.write(to: url, options: .atomic)
        photos.insert(url, at: 0)
    }

    func remove(_ url: URL) throws {
        guard photos.contains(url) else { return }
        try FileManager.default.removeItem(at: url)
        photos.removeAll { $0 == url }
    }
}

private struct WallpaperThumbnail: View {
    let url: URL
    @State private var thumbnail: UIImage?
    var body: some View {
        Color.secondary.opacity(0.08).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let thumbnail { Image(uiImage: thumbnail).resizable().scaledToFill() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .task(id: url) {
                let file = url
                let image = await Task.detached {
                    guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return Optional<CGImage>.none }
                    return ThemeWallpapers.image(data, side: 320)
                }.value
                if !Task.isCancelled, let image { thumbnail = UIImage(cgImage: image) }
            }
    }
}

// 相册由设置表单持有，避免列表行复用和编辑页入场时再次弹窗。
@MainActor
private final class WallpaperPresentation: ObservableObject {
    enum Target {
        case image(WallpaperTarget, WallpaperSlot?)
        case gallery
    }
    struct Crop: Identifiable {
        let id = UUID()
        let target: WallpaperTarget
        let slot: WallpaperSlot?
        let source: UIImage
    }

    @Published var crop: Crop?
    @Published var picking = false
    @Published var picks: [PhotosPickerItem] = []
    @Published var importing = false
    @Published var error = false
    private var target: Target = .gallery

    var limit: Int {
        if case .gallery = target { return max(1, ThemeWallpapers.limit - ThemeWallpapers.shared.photos.count) }
        return 1
    }

    func choose(_ target: Target) {
        guard !picking, !importing else { return }
        self.target = target
        picks = []
        picking = true
    }

    // PhotosPicker 对选择和关闭的两个绑定没有固定更新顺序。取消时没有素材，不进入编辑器。
    func finishPicking() {
        guard !picking, !picks.isEmpty, !importing else { return }
        let items = picks
        picks = []
        importing = true
        Task { [target] in
            defer { importing = false }
            for item in items {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else { error = true; continue }
                    switch target {
                    case .image(let orientation, let slot):
                        guard let image = UIImage(data: data) else { error = true; return }
                        crop = Crop(target: orientation, slot: slot,
                                    source: WallpaperCropView.downscale(image, maxSide: 2400))
                    case .gallery: try await ThemeWallpapers.shared.add(data)
                    }
                } catch { self.error = true }
            }
        }
    }
}

struct WallpaperPresenter: ViewModifier {
    @StateObject private var presentation = WallpaperPresentation()
    @AppStorage("libraryWallpaper") private var portrait = Data()
    @AppStorage("libraryWallpaperLandscape") private var landscape = Data()

    func body(content: Content) -> some View {
        content
            .environmentObject(presentation)
            .photosPicker(isPresented: $presentation.picking, selection: $presentation.picks,
                          maxSelectionCount: presentation.limit, matching: .images)
            .onChange(of: presentation.picks) { _ in presentation.finishPicking() }
            .onChange(of: presentation.picking) { _ in presentation.finishPicking() }
            .sheet(item: $presentation.crop) { request in
                WallpaperCropView(target: request.target, initialImage: request.source) { data in
                    guard let data else { return }
                    if let slot = request.slot {
                        do { try ThemeWallpapers.shared.apply(data, to: slot) } catch { presentation.error = true }
                    } else if request.target == .portrait { portrait = data } else { landscape = data }
                }
            }
            .alert("壁纸操作失败，请检查图片或可用空间", isPresented: $presentation.error) { Button("好") {} }
    }
}

struct WallpaperSettingsSection: View {
    @EnvironmentObject private var presentation: WallpaperPresentation
    @ObservedObject private var store = ThemeWallpapers.shared
    @AppStorage("libraryWallpaper") private var portrait = Data()
    @AppStorage("libraryWallpaperLandscape") private var landscape = Data()
    @AppStorage("libraryWallpaperAllTabs") private var allTabs = true
    private struct Selection: Identifiable {
        let id: URL
    }
    private enum Choice {
        case assign(URL, WallpaperSlot)
        case delete(URL)
    }
    @State private var selected: Selection?
    @State private var choice: Choice?
    @State private var removing: URL?
    @State private var expanded = false

    var body: some View {
        Section("壁纸") {
            Menu {
                Button("选择竖屏图片") { presentation.choose(.image(.portrait, nil)) }
                Button("选择横屏图片") { presentation.choose(.image(.landscape, nil)) }
                if !portrait.isEmpty { Button("清除竖屏壁纸", role: .destructive) { portrait = Data() } }
                if !landscape.isEmpty { Button("清除横屏壁纸", role: .destructive) { landscape = Data() } }
            } label: {
                HStack {
                    Text("通用壁纸")
                    Spacer()
                    Text((portrait.isEmpty ? "竖屏未设置" : "竖屏已设置") + " · " + (landscape.isEmpty ? "横屏未设置" : "横屏已设置"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(WallpaperSlot.all) { slot in
                Menu {
                    Button("选择图片") { presentation.choose(.image(slot.target, slot)) }
                    if store.active[slot] != nil {
                        Button("清除图片壁纸", role: .destructive) {
                            do { try store.apply(nil, to: slot) } catch { presentation.error = true }
                        }
                    }
                } label: {
                    HStack {
                        Text(slot.title).foregroundStyle(.primary)
                        Spacer()
                        if let data = store.active[slot], let image = LibraryWallpaperCache.image(data) {
                            Image(uiImage: image).resizable().scaledToFill().frame(width: 44, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                        } else {
                            Text(store.active[slot.alternate] != nil
                                 ? (slot.dark ? "沿用浅色" : "沿用深色") : "沿用通用壁纸")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Toggle("壁纸用于其他板块页", isOn: $allTabs)
            gallery
        }
        .disabled(presentation.importing)
    }

    private var gallery: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("壁纸库").font(.headline)
                Spacer()
                Button(expanded ? "收起" : "查看全部 (\(store.photos.count))") { expanded.toggle() }
                    .disabled(store.photos.count <= 8)
                Button { presentation.choose(.gallery) } label: {
                    Text(presentation.importing ? "导入中…" : "＋ 添加图片")
                }
                .disabled(presentation.importing || store.photos.count >= ThemeWallpapers.limit)
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
            Text("最多保存 20 张，点击缩略图设置壁纸或删除。")
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(Array(store.photos.prefix(expanded ? 20 : 8)), id: \.self) { url in
                    Button { selected = Selection(id: url) } label: { WallpaperThumbnail(url: url) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("设置壁纸")
                }
            }
        }
        .sheet(item: $selected, onDismiss: performChoice) { selection in
            VStack(spacing: 0) {
                Text("此壁纸作用于").font(.headline).padding()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(WallpaperSlot.all) { slot in
                            Divider()
                            Button {
                                choice = .assign(selection.id, slot)
                                selected = nil
                            } label: {
                                Text(slot.title).frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            choice = .delete(selection.id)
                            selected = nil
                        } label: {
                            Label("删除", systemImage: "trash").frame(maxWidth: .infinity, minHeight: 52)
                                .contentShape(Rectangle())
                        }
                    }
                }
            }
            .padding(.horizontal)
            .presentationDetents([.height(560), .large])
            .presentationDragIndicator(.visible)
        }
        .alert("从壁纸库删除这张图片？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { url in
            Button("删除", role: .destructive) {
                do { try store.remove(url) } catch { presentation.error = true }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("已应用的壁纸和系统相册原图会保留。") }
    }

    private func performChoice() {
        defer { choice = nil }
        switch choice {
        case .assign(let url, let slot):
            guard let image = UIImage(contentsOfFile: url.path) else { presentation.error = true; return }
            presentation.crop = .init(target: slot.target, slot: slot, source: image)
        case .delete(let url): removing = url
        case nil: break
        }
    }
}
#endif
