#if os(iOS)
import SwiftUI
import CryptoKit
import UIKit

private struct MobileRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let size: Int64
        let digest: String?
        let state: String?
    }

    let tag_name: String
    let body: String?
    let assets: [Asset]
    static let releases = "https://github.com/cccccc12312/Antunes/releases/"
    static let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    static let ignoredKey = "mobileUpdates.ignored"
    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }
    var notes: String {
        guard let body, !body.isEmpty else { return "本次更新暂无说明" }
        return body
    }
    var ipa: Asset? {
        assets.first { $0.name == "Antunes-\(version).ipa" && $0.size > 0 && ($0.state ?? "uploaded") == "uploaded" }
    }
    var newer: Bool {
        let remote = version.split(separator: ".").map { Int($0) ?? 0 }
        let local = Self.current.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(remote.count, local.count) {
            let a = index < remote.count ? remote[index] : 0
            let b = index < local.count ? local[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    static func latest() async throws -> MobileRelease {
        for endpoint in ["https://api.github.com/repos/cccccc12312/Antunes/releases/latest",
                         releases + "latest/download/update.json"] {
            do {
                let request = URLRequest(url: URL(string: endpoint)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
                      data.count <= 2_097_152 else { continue }
                let release = try JSONDecoder().decode(Self.self, from: data)
                guard release.tag_name.range(of: #"^v?[0-9]{1,9}(\.[0-9]{1,9}){1,3}$"#,
                                             options: .regularExpression) != nil else { continue }
                return release
            } catch { try Task.checkCancellation() }
        }
        throw URLError(.badServerResponse)
    }

    static func download(_ url: URL, asset: Asset,
                         report: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard let digest = asset.digest?.lowercased(),
              digest.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
            throw URLError(.cannotDecodeContentData)
        }
        let downloader = IPAProgress(size: asset.size, filename: asset.name, report: report)
        let (temp, response) = try await downloader.download(url)
        var verified = false
        defer {
            if !verified { try? FileManager.default.removeItem(at: temp.deletingLastPathComponent()) }
        }
        try Task.checkCancellation()
        let data = try Data(contentsOf: temp, options: .mappedIfSafe)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              data.count == asset.size, data.starts(with: [0x50, 0x4b, 0x03, 0x04]) else {
            throw URLError(.cannotDecodeContentData)
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == "sha256:" + hash else { throw URLError(.cannotDecodeContentData) }
        try Task.checkCancellation()
        verified = true
        return temp
    }
}

private final class IPAProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let filename: String
    private let size: Int64
    private let report: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    private var settled = false

    init(size: Int64, filename: String, report: @escaping @Sendable (Double) -> Void) {
        self.filename = filename
        self.size = size
        self.report = report
    }

    func download(_ url: URL) async throws -> (URL, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        lock.withLock { self.session = session }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let task = session.downloadTask(with: url)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            cancel()
        }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let pending = continuation
        if pending != nil {
            continuation = nil
            settled = true
        }
        let session = self.session
        self.session = nil
        self.task = nil
        lock.unlock()
        session?.invalidateAndCancel()
        pending?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        guard !settled else {
            lock.unlock()
            if case .success(let (file, _)) = result {
                try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            }
            return
        }
        settled = true
        let pending = continuation
        continuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        pending?.resume(with: result)
        session?.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            guard let response = downloadTask.response else { throw URLError(.badServerResponse) }
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent(filename)
            try manager.moveItem(at: location, to: file)
            finish(.success((file, response)))
        } catch {
            try? manager.removeItem(at: directory)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard size > 0 else { return }
        report(min(1, max(0, Double(totalBytesWritten) / Double(size))))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
        else { finish(.failure(URLError(.badServerResponse))) }
    }
}

struct StartupUpdateCheck: ViewModifier {
    let canPresent: Bool
    @State private var checked = false
    @State private var offer: MobileRelease?
    @State private var showing = false
    @State private var presented = false

    private func presentIfPossible() {
        guard offer != nil, canPresent, !presented else { return }
        presented = true
        showing = true
    }

    func body(content: Content) -> some View {
        content.task {
            guard !checked else { return }
            checked = true
            guard let release = try? await MobileRelease.latest(), !Task.isCancelled,
                  release.newer, release.ipa != nil,
                  UserDefaults.standard.string(forKey: MobileRelease.ignoredKey) != release.version else { return }
            offer = release
        }
        .onChange(of: offer?.version) { _ in
            presentIfPossible()
        }
        .onChange(of: canPresent) { _ in
            presentIfPossible()
        }
        .sheet(isPresented: $showing) {
            if let offer { MobileUpdateSheet(offer: offer) }
        }
    }
}

struct MobileUpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var release: MobileRelease?
    @State private var message: String?
    @State private var progress: Double?
    @State private var file: URL?
    @State private var downloading = false
    @State private var handingOff = false

    init() {}
    fileprivate init(offer: MobileRelease) { _release = State(initialValue: offer) }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.circle.fill").font(.largeTitle).foregroundStyle(Theme.accent)
            if let file {
                Text("下载完成").font(.title2.bold())
                Text("将 IPA 分享给签名工具，或存储到「文件」后手动侧载。")
                ShareLink(item: file) { Text("导入签名工具或保存") }.buttonStyle(.borderedProminent)
            } else if let release, let asset = release.ipa,
                      let url = URL(string: MobileRelease.releases + "download/" + release.tag_name + "/" + asset.name) {
                Text("发现新版本 \(release.version)").font(.title2.bold())
                Text("当前版本 \(MobileRelease.current)").foregroundStyle(.secondary)
                ScrollView {
                    Text(verbatim: release.notes)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if downloading {
                    ProgressView(value: progress ?? 0)
                    Text("正在下载 \(Int((progress ?? 0) * 100))%").monospacedDigit()
                } else {
                    if let message { Text(message).font(.footnote) }
                    Button("下载 IPA 手动侧载") { downloading = true }.buttonStyle(.borderedProminent)
                    Button("通过 TrollStore 安装") {
                        var components = URLComponents(string: "apple-magnifier://install")
                        components?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
                        guard let link = components?.url else { return }
                        handingOff = true
                        UIApplication.shared.open(link) { success in
                            handingOff = false
                            if success { dismiss() }
                            else { message = "无法打开 TrollStore，请下载 IPA 手动侧载。" }
                        }
                    }
                    Button("忽略此版本") {
                        UserDefaults.standard.set(release.version, forKey: MobileRelease.ignoredKey)
                        dismiss()
                    }.foregroundStyle(.secondary)
                }
            } else if let message {
                Text(message)
                Link("查看发布页", destination: URL(string: MobileRelease.releases + "latest")!)
            } else {
                ProgressView("正在检查更新…")
            }
            Button(downloading ? "取消下载" : (release == nil || file != nil ? "关闭" : "稍后")) { dismiss() }
        }
        .disabled(handingOff)
        .padding(24)
        .presentationDetents([.medium, .large])
        .task {
            guard release == nil else { return }
            do {
                let latest = try await MobileRelease.latest()
                if !latest.newer { message = "已是最新版本 \(MobileRelease.current)" }
                else if latest.ipa == nil { message = "新版本暂未提供 iOS 安装包。" }
                else { release = latest }
            } catch { message = "无法获取最新版本，请稍后重试。" }
        }
        .task(id: downloading) {
            guard downloading, let release, let asset = release.ipa,
                  let url = URL(string: MobileRelease.releases + "download/" + release.tag_name + "/" + asset.name) else { return }
            progress = 0
            message = nil
            do {
                file = try await MobileRelease.download(url, asset: asset) { fraction in
                    Task { @MainActor in progress = fraction }
                }
            } catch is CancellationError {
                downloading = false
                return
            } catch {
                if Task.isCancelled {
                    downloading = false
                    return
                }
                message = "下载失败或文件校验未通过，请重试。"
            }
            downloading = false
        }
    }
}
#endif
