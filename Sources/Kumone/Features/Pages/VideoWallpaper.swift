#if os(iOS)
import SwiftUI
import PhotosUI
import AVFoundation
import CoreTransferable
import UniformTypeIdentifiers

enum WallpaperMovies {
    static let directory = KumonePaths.applicationSupport.appendingPathComponent("VideoWallpapers", isDirectory: true)

    static func url(_ name: String) -> URL? {
        guard !name.isEmpty, URL(fileURLWithPath: name).lastPathComponent == name,
              UUID(uuidString: (name as NSString).deletingPathExtension) != nil else { return nil }
        return directory.appendingPathComponent(name)
    }

    static func discard(_ name: String) {
        if let file = url(name) { try? FileManager.default.removeItem(at: file) }
    }
}

// The picker owns the source URL only during the transfer. Copy the original
// file directly, without decoding it into Data or asking Photos to export it.
private struct WallpaperImport: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            var directory = WallpaperMovies.directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try directory.setResourceValues(flags)
            let ext = received.file.pathExtension
            let destination = directory.appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext.isEmpty ? "mov" : ext)
            do {
                try FileManager.default.copyItem(at: received.file, to: destination)
                try Task.checkCancellation()
                return WallpaperImport(file: destination)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
    }
}

// A single player follows the visible tab. Only the video track enters the
// composition, so audio cannot claim a session or extend a loop past its last frame.
@MainActor
final class WallpaperMoviePlayer: ObservableObject {
    private let player = AVQueuePlayer()
    private var loop: AVPlayerLooper?
    private var preparing: Task<Void, Never>?
    private var idleRelease: Task<Void, Never>?
    private var rebindTask: Task<Void, Never>?
    private var status: NSKeyValueObservation?
    private var ready: NSKeyValueObservation?
    private var source: URL?
    private weak var host: WallpaperMovieHost?
    private var running = false

    init() {
        player.isMuted = true
        player.volume = 0
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
    }

    private func bindLayer(_ view: WallpaperMovieHost, nudgePlayback: Bool) {
        ready = nil
        view.videoLayer.videoGravity = .resizeAspectFill
        view.videoLayer.player = nil
        view.videoLayer.player = player
        ready = view.videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak view] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { [weak view] in
                guard view?.videoLayer.isReadyForDisplay == true else { return }
                view?.onReady?()
            }
        }
        if nudgePlayback && running && loop != nil {
            player.pause()
            player.play()
        }
    }

    func hostDidMoveToWindow(_ view: WallpaperMovieHost) {
        guard view === host, view.window != nil else { return }
        guard view.videoLayer.player !== player || !view.videoLayer.isReadyForDisplay else { return }
        bindLayer(view, nudgePlayback: true)
    }

    func attach(_ view: WallpaperMovieHost, url: URL, play: Bool) {
        idleRelease?.cancel()
        idleRelease = nil
        rebindTask?.cancel()
        rebindTask = nil
        let switchedHost = host !== view
        let needsPrepare = source != url || (loop == nil && preparing == nil)
        running = play
        if switchedHost || needsPrepare {
            ready = nil
            host?.videoLayer.player = nil
            host = view
            if needsPrepare {
                reset()
                source = url
                preparing = Task { [weak self] in
                    do {
                        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let (range, transform) = try await video.load(.timeRange, .preferredTransform)
                        let composition = AVMutableComposition()
                        guard range.duration.isNumeric, range.duration.seconds > 0,
                              let track = composition.addMutableTrack(withMediaType: .video,
                                  preferredTrackID: kCMPersistentTrackID_Invalid) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        try track.insertTimeRange(range, of: video, at: .zero)
                        track.preferredTransform = transform
                        guard let self, !Task.isCancelled, self.source == url else { return }
                        let item = AVPlayerItem(asset: composition)
                        let looper = AVPlayerLooper(player: self.player, templateItem: item)
                        self.loop = looper
                        self.status = looper.observe(\.status, options: [.initial, .new]) { [weak self] loop, _ in
                            guard loop.status == .failed else { return }
                            DispatchQueue.main.async { self?.fail(url) }
                        }
                        if let activeHost = self.host {
                            self.bindLayer(activeHost, nudgePlayback: false)
                        }
                        if self.running { self.player.play() }
                    } catch {
                        if !Task.isCancelled { self?.fail(url) }
                    }
                }
            }
            bindLayer(view, nudgePlayback: switchedHost && !needsPrepare && view.window != nil)
            if switchedHost && !needsPrepare {
                rebindTask = Task { @MainActor [weak self, weak view] in
                    await Task.yield()
                    guard !Task.isCancelled, let self, let view,
                          self.host === view, view.window != nil,
                          !view.videoLayer.isReadyForDisplay else { return }
                    self.bindLayer(view, nudgePlayback: true)
                }
            }
        }
        if play {
            if loop != nil && player.timeControlStatus != .playing {
                player.play()
            }
        } else {
            player.pause()
        }
    }

    private func fail(_ url: URL) {
        guard source == url else { return }
        player.pause()
        host?.onFailure?()
    }

    func detach(_ view: WallpaperMovieHost) {
        guard view === host else { return }
        rebindTask?.cancel()
        rebindTask = nil
        ready = nil
        view.videoLayer.player = nil
        host = nil
        running = false
        player.pause()
        // Brief tab switches can reuse the prepared loop. A cleared wallpaper
        // must eventually let go of the file and the decoder.
        idleRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.host == nil else { return }
            self.reset()
        }
    }

    func reset() {
        preparing?.cancel()
        preparing = nil
        rebindTask?.cancel()
        rebindTask = nil
        status = nil
        player.pause()
        loop?.disableLooping()
        loop = nil
        player.removeAllItems()
        source = nil
    }
}

final class WallpaperMovieHost: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    weak var engine: WallpaperMoviePlayer?
    var onReady: (() -> Void)?
    var onFailure: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            engine?.hostDidMoveToWindow(self)
        }
    }
}

struct WallpaperMovieSurface: UIViewRepresentable {
    let engine: WallpaperMoviePlayer
    let url: URL
    var play = true
    var onReady: (() -> Void)?
    var onFailure: (() -> Void)?
    @Environment(\.scenePhase) private var scenePhase

    func makeUIView(context: Context) -> WallpaperMovieHost {
        let view = WallpaperMovieHost()
        view.engine = engine
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: WallpaperMovieHost, context: Context) {
        view.onReady = onReady
        view.onFailure = onFailure
        engine.attach(view, url: url, play: play && scenePhase == .active)
    }

    static func dismantleUIView(_ view: WallpaperMovieHost, coordinator: ()) {
        view.engine?.detach(view)
    }
}

struct VideoWallpaperPicker: View {
    let target: WallpaperTarget
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var preview = WallpaperMoviePlayer()
    @State private var selection: PhotosPickerItem?
    @State private var selecting = false
    @State private var file: URL?
    @State private var message: String?
    @State private var ready = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ZStack {
                    Color.black
                    if let file {
                        WallpaperMovieSurface(engine: preview, url: file, onReady: { ready = true },
                            onFailure: { ready = false; message = "设备无法播放此视频，请换一个视频。" })
                            .id(file)
                    }
                    if let message {
                        Text(message).foregroundStyle(.white).padding()
                    } else if !ready && selection != nil {
                        ProgressView("正在准备原视频…").tint(.white).foregroundStyle(.white)
                    } else if selection == nil {
                        Button("选择视频") { selecting = true }.foregroundStyle(.white)
                    }
                }
                .aspectRatio(target.ratio, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                Text("原画质 · 静音循环 · 居中铺满")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button("选择视频") { selecting = true } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        guard ready, let file else { return }
                        self.file = nil
                        onSave(file.lastPathComponent)
                        dismiss()
                    }.disabled(!ready)
                }
            }
        }
        .photosPicker(isPresented: $selecting, selection: $selection, matching: .videos, preferredItemEncoding: .current)
        .onAppear { if selection == nil { selecting = true } }
        .task(id: selection) {
            guard let selection else { return }
            discardPreview()
            message = nil
            do {
                guard let video = try await selection.loadTransferable(type: WallpaperImport.self) else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                if Task.isCancelled { WallpaperMovies.discard(video.file.lastPathComponent); return }
                file = video.file
            } catch {
                if !Task.isCancelled { message = "无法导入原视频，请检查格式、可用空间和下载状态。" }
            }
        }
        .onDisappear { discardPreview() }
    }

    private func discardPreview() {
        ready = false
        preview.reset()
        if let file { WallpaperMovies.discard(file.lastPathComponent) }
        file = nil
    }
}
#endif
