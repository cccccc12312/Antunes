import CryptoKit
import Foundation
import ImageIO
import Testing
@testable import KumoneCore

private final class ThumbnailFailureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

@Suite("Image thumbnails")
struct ImageThumbnailTests {
    private let cover = "https://example.test/large-cover.jpg"

    @Test func qqAlbumArtworkHandlesEmptyAndAlternateFields() {
        let album = QQAlbumArtwork(["albumMID": " ", "albumMid": "abc123", "albumPic": ""], albumResult: true)
        #expect(album.cover.hasSuffix("M000abc123.jpg"))
        let song = QQAlbumArtwork(["mid": "songOnly", "album": ["mid": "album1", "pmid": "photo1"]])
        #expect(song.mid == "album1")
        #expect(song.cover.hasSuffix("M000photo1.jpg"))
        #expect(QQAlbumArtwork(["mid": "songOnly"]).cover.isEmpty)
        #expect(QQAlbumArtwork(["albumPic": "//example.test/art.jpg"]).cover == "https://example.test/art.jpg")
        #expect(QQAlbumArtwork(["album": ["mid": ""], "albumMID": "alt1"]).mid == "alt1")
    }

    @Test func qqSuggestionsOnlyAcceptDetailsForTheSameSong() {
        let suggestion: [String: Any] = ["mid": "song1", "name": "谁", "id": 1]
        let other: [String: Any] = ["mid": "song2", "name": "谁", "interval": 111,
                                    "album": ["mid": "otherAlbum"]]
        #expect(QQSearchMetadata.needsDetail(QQSearchMetadata.merging(suggestion, detail: other)))
        let detail: [String: Any] = ["mid": "song1", "interval": "277",
                                     "album": ["mid": "album1"], "file": ["media_mid": "media1"]]
        let result = QQSearchMetadata.merging(suggestion, detail: detail)
        #expect(!QQSearchMetadata.needsDetail(result))
        #expect(QQSearchMetadata.seconds(result) == 277)
        #expect(QQAlbumArtwork(result).cover.hasSuffix("M000album1.jpg"))
        #expect(QQMusicAuth.mediaIdentifier(result, fallback: "song1") == "media1")
        let partial = QQSearchMetadata.merging(result, detail: ["mid": "song1", "interval": 0])
        #expect(QQSearchMetadata.seconds(partial) == 277)
        #expect(QQAlbumArtwork(partial).mid == "album1")
    }

    @Test func qqSearchKeepsAlbumIdentityWhenFillingACover() {
        let missing = AlbumRef(id: 41, name: "Album", picUrl: nil)
        let other = AlbumRef(id: 42, name: "Album", picUrl: cover)
        #expect(missing.fillingQQArtwork(from: other).picUrl == nil)
        let source = AlbumRef(id: 41, name: "", picUrl: cover)
        let result = missing.fillingQQArtwork(from: source)
        #expect(result.name == "Album")
        #expect(result.picUrl == cover)
    }

    @Test func qqMissingThumbnailUsesAnotherSizeWithoutPollutingTheCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = "https://y.gtimg.cn/music/photo_new/T002R800x800M000album1.jpg"
        let small = try #require(original.resizedImageURL(128))
        let medium = try #require(original.resizedImageURL(500))
        let large = try #require(original.resizedImageURL(800))
        #expect(ImageCache.qqAlbumVariants(for: small) == [medium, large])
        #expect(ImageCache.qqAlbumVariants(for: small.appendingPathComponent("other.jpg")).isEmpty)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThumbnailFailureProtocol.self]
        let data = try largeCover()
        let cache = ImageCache(directory: root, session: URLSession(configuration: config),
                               offlineArtwork: { $0 == medium ? data : nil })
        let image = await cache.image(for: small)
        #expect(image != nil)
        #expect(cache.cachedImage(for: small) == nil)
        #expect(cache.cachedImage(for: medium) != nil)
        #expect(cache.cachedPreview(for: large) != nil)
    }

    @Test func resizingReplacesAnExistingSizeAndPreservesOtherParameters() throws {
        let url = try #require("http://example.test/cover.jpg?param=2048y2048&version=2".resizedImageURL(96))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.queryItems?.filter { $0.name == "param" }.map(\.value) == ["96y96"])
        #expect(components.queryItems?.first { $0.name == "version" }?.value == "2")
    }

    @Test(arguments: [false, true])
    func originalArtworkIsDecodedAtTheRequestedSize(fromDisk: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try largeCover()
        let url = try #require(cover.resizedImageURL(96))
        if fromDisk { try seed(data, url: url, root: root) }
        let cache = ImageCache(directory: root, offlineArtwork: { _ in data })

        let image = try #require(await cache.image(for: url))
        let pixels = try cgImage(image)
        #expect(pixels.width == 96 && pixels.height == 48)
        #expect(pixels.bytesPerRow * pixels.height <= 96 * 48 * 8)
        #expect(try cgImage(#require(cache.cachedImage(for: url))).width == 96)

        // A row thumbnail must not replace the larger detail rendition.
        let detailURL = try #require(cover.resizedImageURL(768))
        let detail = try #require(await cache.image(for: detailURL))
        #expect(try cgImage(detail).width == 768)
        #expect(try cgImage(#require(cache.cachedImage(for: url))).width == 96)
    }

    @Test(arguments: [false, true])
    func largerFallbackIsBoundedWithoutBeingCachedAsAnExactAnswer(warmMemory: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let largeURL = try #require(cover.resizedImageURL(768))
        try seed(largeCover(), url: largeURL, root: root)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThumbnailFailureProtocol.self]
        let cache = ImageCache(directory: root, session: URLSession(configuration: config), offlineArtwork: { _ in nil })
        if warmMemory { _ = await cache.image(for: largeURL) }
        let smallURL = try #require(cover.resizedImageURL(96))
        let image = try #require(await cache.image(for: smallURL, onCachedImage: { preview in
            #expect(preview.size.width == 96 && preview.size.height == 48)
        }))
        #expect(try cgImage(image).width == 96)
        #expect(cache.cachedImage(for: smallURL) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
    }

    @Test func smallOriginalIsNotUpscaled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try largeCover(width: 32, height: 16)
        let cache = ImageCache(directory: root, offlineArtwork: { _ in data })
        let url = try #require(cover.resizedImageURL(96))
        let image = try #require(await cache.image(for: url))
        #expect(try cgImage(image).width == 32)
    }

    /// A playlist row caches the 80/96 rendition; the detail hero asks for a
    /// larger one. Without a same-tick variant lookup the hero's first frames
    /// draw the placeholder — the cover flash on every push.
    @Test func residentVariantSeedsALargerRequestWithoutAwaitingTheCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try largeCover()
        let rowURL = try #require(cover.resizedImageURL(96))
        let heroURL = try #require(cover.resizedImageURL(768))
        let cache = ImageCache(directory: root, offlineArtwork: { _ in data })

        _ = try #require(await cache.image(for: rowURL))
        // Not the requested size: only the resident row thumbnail can answer.
        #expect(cache.cachedImage(for: heroURL) == nil)
        #expect(try cgImage(#require(cache.cachedPreview(for: heroURL))).width == 96)
        // The upgrade is still possible, so the preview never becomes final.
        #expect(try cgImage(#require(await cache.image(for: heroURL))).width == 768)
    }

    @Test func aDiskRenditionEntersMemoryOnlyWhenWarmedOffTheViewPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = try largeCover()
        let heroURL = try #require(cover.resizedImageURL(384))
        try seed(data, url: heroURL, root: root)
        // A fresh cache has nothing resident: only the disk file can answer.
        let cache = ImageCache(directory: root, offlineArtwork: { _ in nil })
        #expect(cache.cachedPreview(for: heroURL) == nil)
        await cache.warmDiskThumbnails([heroURL])
        #expect(try cgImage(#require(cache.cachedPreview(for: heroURL))).width == 384)
    }

    @Test func aMissingCoverDoesNotEraseArtworkForTheSameAlbum() throws {
        let decoder = JSONDecoder()
        let cached = try decoder.decode(Track.self, from: Data(
            #"{"id":1,"al":{"id":2,"picUrl":"https://example.test/cover.jpg"}}"#.utf8))
        let partial = try decoder.decode(Track.self, from: Data(
            #"{"id":1,"name":"New title","al":{"id":2}}"#.utf8))
        let changedAlbum = try decoder.decode(Track.self, from: Data(
            #"{"id":1,"al":{"id":3}}"#.utf8))

        let merged = partial.preservingCover(from: cached)
        #expect(merged.name == "New title")
        #expect(merged.album.picUrl == cached.album.picUrl)
        #expect(changedAlbum.preservingCover(from: cached).album.picUrl == nil)
    }

    private func largeCover(width: Int = 2_048, height: Int = 1_024) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func seed(_ data: Data, url: URL, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = Insecure.MD5.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        try data.write(to: root.appendingPathComponent(key))
    }

    private func cgImage(_ image: PlatformImage) throws -> CGImage {
        #if os(macOS)
        return try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #else
        return try #require(image.cgImage)
        #endif
    }
}
