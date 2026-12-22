#if os(iOS)
import AVFoundation
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import os
import UIKit

/// Turns static cover art into the 3:4 video iOS 26 needs for
/// its full-screen lock-screen artwork presentation. The video is a still image throughout;
/// the encoding exists only because MediaPlayer accepts animated artwork as a
/// movie asset. Generated movies are kept in a small LRU cache (100 MiB max).
@MainActor
final class LockScreenArtworkStore {
    static let shared = LockScreenArtworkStore()
    private static let logger = Logger(subsystem: "sb.moe.kumone", category: "LockScreenArtwork")

    nonisolated static let maximumBytes: Int64 = 100 * 1024 * 1024
    private static let width = 1080
    private static let height = 1440
    private static let horizontalBleed = 4
    private static let cacheFormat = "native-3x4-bleed-gradient-v7"
    private static let framesPerSecond: Int32 = 30
    private static let frameCount = 60
    private static let videoExtension = "mp4"

    private struct CacheFile {
        let url: URL
        let size: Int64
        let lastUsed: Date
    }

    private enum Failure: Error {
        case pixelBufferPoolUnavailable
        case pixelBufferAllocationFailed
    }

    private let directory: URL
    private let now: () -> Date
    private var inflight: [String: Task<URL?, Never>] = [:]
    private var generation = 0
    private let previews = NSCache<NSURL, UIImage>()
    private var previewTasks: [URL: Task<UIImage?, Never>] = [:]
    private var nextCover: URL?
    private var warmup: Task<Void, Never>?


    init(directory: URL = KumonePaths.lockScreenArtwork, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
        previews.countLimit = 4
        previews.totalCostLimit = 12 * 1024 * 1024
    }

    /// A cover's generated artwork depends only on its (resized) URL, so tracks
    /// and albums sharing the same artwork share one tiny video on disk.
    private static func coverURL(for track: Track) -> URL? {
        track.album.picUrl?.resizedImageURL(1024)
    }

    static func cacheKey(for coverURL: URL) -> String {
        SHA256.hash(data: Data("\(cacheFormat)|\(coverURL.absoluteString)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func videoURL(forKey key: String) -> URL {
        directory.appendingPathComponent("\(key).\(Self.videoExtension)", isDirectory: false)
    }

    /// The cached movie, without waiting or starting a render.
    func cached(for track: Track) -> URL? {
        guard let coverURL = Self.coverURL(for: track) else { return nil }
        return existingVideo(forKey: Self.cacheKey(for: coverURL))
    }

    private func existingVideo(forKey key: String) -> URL? {
        let url = videoURL(forKey: key)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0, size <= Self.maximumBytes else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
        return url
    }

    /// The full-screen movie for this track's cover, reusing the cache or rendering it
    /// locally on demand. Returns nil when there is no artwork or the system
    /// cannot decode/encode it; playback itself is never affected.
    func video(for track: Track) async -> URL? {
        guard let coverURL = Self.coverURL(for: track) else { return nil }
        let key = Self.cacheKey(for: coverURL)
        if let cached = existingVideo(forKey: key) { return cached }
        if let existing = inflight[key] { return await existing.value }

        let started = generation
        let directory = self.directory
        let task = Task<URL?, Never> { [weak self] in
            guard let image = await ImageCache.shared.image(for: coverURL), !Task.isCancelled,
                  let pixels = Self.normalizedCGImage(from: image) else { return nil }
            guard let result = await Self.generateVideo(from: pixels, key: key, in: directory) else { return nil }
            guard let self else {
                try? FileManager.default.removeItem(at: result)
                return nil
            }
            guard self.generation == started else {
                try? FileManager.default.removeItem(at: result)
                return nil
            }
            self.trim(keeping: result.lastPathComponent)
            return FileManager.default.fileExists(atPath: result.path) ? result : nil
        }
        inflight[key] = task
        let result = await task.value
        if inflight[key] == task { inflight[key] = nil }
        return result
    }

    /// Drops every generated movie and prevents in-flight renders from being
    /// published after the cache owner clears storage.
    func clear() {
        generation += 1
        prepareNext(nil)
        for task in previewTasks.values { task.cancel() }
        previewTasks.removeAll()
        previews.removeAllObjects()
        for task in inflight.values { task.cancel() }
        inflight.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    func cachedPreview(for url: URL) -> UIImage? {
        previews.object(forKey: url as NSURL)
    }

    func cachedSquare(for url: URL) -> UIImage? {
        guard let preview = cachedPreview(for: url) else { return nil }
        return Self.square(from: preview)
    }

    // 3:4 全屏帧的封面在中央，系统普通播放器使用方形版本。
    static func square(from preview: UIImage) -> UIImage? {
        guard let frame = preview.cgImage else { return nil }
        let side = min(frame.width, frame.height)
        let rect = CGRect(x: (frame.width - side) / 2, y: (frame.height - side) / 2, width: side, height: side)
        guard let image = frame.cropping(to: rect) else { return nil }
        return UIImage(cgImage: image)
    }

    // 只预热当前系统播放器的下一张图，不在切歌时批量编码视频。
    func prepareNext(_ url: URL?) {
        guard nextCover != url else { return }
        nextCover = url
        warmup?.cancel()
        warmup = nil
        guard let url else { return }
        warmup = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled, let self, self.nextCover == url else { return }
            _ = await self.preview(for: url)
        }
    }

    func preview(for url: URL) async -> UIImage? {
        if let image = cachedPreview(for: url) { return image }
        if let task = previewTasks[url] { return await task.value }
        let started = generation
        let task = Task<UIImage?, Never> { [weak self] in
            // 图片缓存被淘汰但全屏视频仍在时，直接用本地首帧。
            if ImageCache.shared.memoryImage(for: url) == nil,
               let movie = self?.existingVideo(forKey: Self.cacheKey(for: url)) {
                let reader = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
                reader.maximumSize = CGSize(width: 768, height: 1024)
                if let frame = try? await reader.image(at: .zero) {
                    return UIImage(cgImage: frame.image)
                }
            }
            guard !Task.isCancelled, let image = await ImageCache.shared.image(for: url),
                  !Task.isCancelled else { return nil }
            return await Self.renderPreview(image)
        }
        previewTasks[url] = task
        let result = await task.value
        guard generation == started else { return nil }
        previewTasks[url] = nil
        if let result {
            previews.setObject(result, forKey: url as NSURL, cost: 768 * 1024 * 4)
        }
        return result
    }

    private static func renderPreview(_ image: UIImage) async -> UIImage? {
        guard let pixels = normalizedCGImage(from: image) else { return nil }
        let rendered = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            let input = CIImage(cgImage: pixels)
            guard let output = fullScreenComposition(from: input, sourceSize: input.extent.size,
                                                     outputWidth: 768, outputHeight: 1024) else { return nil }
            return CIContext().createCGImage(output, from: CGRect(x: 0, y: 0, width: 768, height: 1024))
        }.value
        return rendered.map { UIImage(cgImage: $0) }
    }

    private static func normalizedCGImage(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let pixels = image.cgImage { return pixels }
        // Covers decoded from local files can carry EXIF orientation; bake it
        // into the pixels so the lock-screen frame is upright.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    /// Runs off the main actor: fetch/encode readiness never blocks scrolling
    /// or the now-playing UI. The source is always a single still image, so
    /// every frame is identical and the video loops without a visible seam.
    nonisolated private static func generateVideo(from pixels: CGImage, key: String, in directory: URL) async -> URL? {
        let fileManager = FileManager.default
        let destination = directory.appendingPathComponent("\(key).\(videoExtension)", isDirectory: false)
        let temporary = directory.appendingPathComponent(".\(key)-\(UUID().uuidString).\(videoExtension)", isDirectory: false)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.removeItem(at: temporary)

            let source = CIImage(cgImage: pixels)
            let sourceExtent = source.extent
            guard sourceExtent.width > 0, sourceExtent.height > 0 else { throw CocoaError(.fileReadUnknown) }
            let width = CGFloat(Self.width), height = CGFloat(Self.height)
            guard let framed = Self.fullScreenComposition(
                from: source.transformed(by: CGAffineTransform(
                    translationX: -sourceExtent.minX, y: -sourceExtent.minY
                )),
                sourceSize: sourceExtent.size,
                outputWidth: width,
                outputHeight: height
            ) else { throw CocoaError(.fileReadUnknown) }

            let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
            let outputSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264.rawValue,
                AVVideoWidthKey: Self.width,
                AVVideoHeightKey: Self.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_500_000,
                    AVVideoMaxKeyFrameIntervalKey: Int(Self.framesPerSecond),
                    AVVideoExpectedSourceFrameRateKey: Int(Self.framesPerSecond),
                ] as [String: Any],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
            input.expectsMediaDataInRealTime = false
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: Self.width,
                kCVPixelBufferHeightKey as String: Self.height,
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
            guard writer.canAdd(input) else { throw CocoaError(.featureUnsupported) }
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            writer.startSession(atSourceTime: .zero)

            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let context = CIContext(options: [.cacheIntermediates: false])
            for frame in 0..<Self.frameCount {
                if Task.isCancelled { throw CancellationError() }
                while !input.isReadyForMoreMediaData {
                    if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    try await Task.sleep(nanoseconds: 2_000_000)
                    if Task.isCancelled { throw CancellationError() }
                }
                guard let pool = adaptor.pixelBufferPool else { throw Failure.pixelBufferPoolUnavailable }
                var allocated: CVPixelBuffer?
                let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &allocated)
                guard status == kCVReturnSuccess, let buffer = allocated else { throw Failure.pixelBufferAllocationFailed }
                context.render(framed, to: buffer, bounds: bounds, colorSpace: colorSpace)
                let time = CMTime(value: Int64(frame), timescale: Self.framesPerSecond)
                guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            }
            input.markAsFinished()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting { continuation.resume() }
            }
            guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            let size = ((try? fileManager.attributesOfItem(atPath: temporary.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0, size <= Self.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            try? fileManager.removeItem(at: temporary)
            if !Task.isCancelled {
                logger.warning("锁屏全屏封面生成失败：\(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
    }

    /// Composes one opaque frame in iOS 26's native 3:4 animated-artwork format:
    /// - the complete cover bleeds slightly past both horizontal edges;
    /// - its top and bottom edges progressively dissolve into a blurred, dimmed
    ///   continuation of the same cover, avoiding a visible box.
    nonisolated static func fullScreenComposition(from source: CIImage,
                                                  sourceSize: CGSize,
                                                  outputWidth: CGFloat,
                                                  outputHeight: CGFloat) -> CIImage? {
        guard sourceSize.width > 0, sourceSize.height > 0,
              outputWidth > 0, outputHeight > 0 else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)

        // Ambient continuation behind the artwork.
        let backdropScale = max(outputWidth / sourceSize.width, outputHeight / sourceSize.height)
        let backdropWidth = sourceSize.width * backdropScale
        let backdropHeight = sourceSize.height * backdropScale
        let backdrop = source
            .transformed(by: CGAffineTransform(scaleX: backdropScale, y: backdropScale))
            .transformed(by: CGAffineTransform(
                translationX: (outputWidth - backdropWidth) / 2,
                y: (outputHeight - backdropHeight) / 2
            ))
            .cropped(to: canvas)
        let blurred = backdrop
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 48.0])
            .cropped(to: canvas)
        let ambience = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: blurred,
            kCIInputSaturationKey: 0.90,
            kCIInputBrightnessKey: -0.06,
            kCIInputContrastKey: 1.02,
        ])?.outputImage?.cropped(to: canvas) ?? blurred

        // Foreground cover: edge-to-edge horizontally, natural aspect ratio.
        let foregroundWidth = outputWidth + CGFloat(Self.horizontalBleed)
        let foregroundScale = foregroundWidth / sourceSize.width
        let foregroundHeight = sourceSize.height * foregroundScale
        let foreground = source
            .transformed(by: CGAffineTransform(scaleX: foregroundScale, y: foregroundScale))
            .transformed(by: CGAffineTransform(
                translationX: (outputWidth - foregroundWidth) / 2,
                y: (outputHeight - foregroundHeight) / 2
            ))

        // Vertical visible extent of the foreground inside the 3:4 frame.
        let visibleBottom = max(0, min(outputHeight, (outputHeight - foregroundHeight) / 2))
        let visibleTop = max(0, min(outputHeight, (outputHeight + foregroundHeight) / 2))
        let visibleHeight = visibleTop - visibleBottom
        guard visibleHeight > 0 else { return nil }
        // Soft top/bottom transition instead of a hard square boundary.
        let fade = max(1, min(170, visibleHeight * 0.16))

        func gradient(y0: CGFloat, _ color0: CIColor,
                      y1: CGFloat, _ color1: CIColor) -> CIImage {
            CIFilter(name: "CILinearGradient", parameters: [
                "inputPoint0": CIVector(x: 0, y: y0),
                "inputPoint1": CIVector(x: 0, y: y1),
                "inputColor0": color0,
                "inputColor1": color1,
            ])?.outputImage ?? CIImage.empty()
        }
        let black = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
        let white = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let bottomRamp = gradient(y0: visibleBottom, black, y1: visibleBottom + fade, white)
        let topRamp = gradient(y0: visibleTop - fade, white, y1: visibleTop, black)
        let mask = bottomRamp
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: topRamp])
            .cropped(to: canvas)
        return foreground
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: ambience,
                kCIInputMaskImageKey: mask,
            ])
            .cropped(to: canvas)
    }

    /// Keeps the directory itself within 100 MiB, evicting least-recently-used
    /// movies first while always retaining the one just produced.
    private func trim(keeping current: String) {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return }
        let files: [CacheFile] = contents.compactMap { url in
            guard url.pathExtension.lowercased() == Self.videoExtension,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return CacheFile(
                url: url,
                size: Int64(values.fileSize ?? 0),
                lastUsed: values.contentModificationDate ?? .distantPast
            )
        }.sorted { $0.lastUsed < $1.lastUsed }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        for file in files where total > Self.maximumBytes {
            guard file.url.lastPathComponent != current else { continue }
            try? fileManager.removeItem(at: file.url)
            total -= file.size
        }
    }
}
#endif
