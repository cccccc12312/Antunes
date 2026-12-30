import Foundation

/// A completed, read-only file; cache eviction cannot remove it while either consumer holds it.
actor CustomSourceAudioFiles {
    struct Key: Hashable, Sendable {
        let scope: String
        let platform: String
        let trackID: Int
        let quality: AudioQuality
        let scripts: [String]
    }

    final class Clip: Sendable {
        let url: URL
        let descriptor: OfflineAudioDescriptor
        let script: String
        let platform: String
        /// 落盘保留的整首文件：跨启动复用，只有淘汰时才删。
        let persists: Bool

        init(url: URL, descriptor: OfflineAudioDescriptor, script: String, platform: String, persists: Bool = false) {
            self.url = url
            self.descriptor = descriptor
            self.script = script
            self.platform = platform
            self.persists = persists
        }

        deinit { if !persists { try? FileManager.default.removeItem(at: url) } }
    }

    /// 落盘条目：音频 + 元信息，文件名由 key 哈希决定，重启后仍能按 key 找回。
    private struct StoredMeta: Codable {
        let descriptor: OfflineAudioDescriptor
        let script: String
        let platform: String
    }

    static let cacheDirectory = (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
        .appendingPathComponent("AnTunes-SharedCustomAudio-v1", isDirectory: true)
    static let shared = CustomSourceAudioFiles(directory: cacheDirectory)
    private final class Reference {
        weak var clip: Clip?
        init(_ clip: Clip) { self.clip = clip }
    }
    private let directory: URL
    private var living: [Key: Reference] = [:]
    // Replacing a key must not hide the previous clip still held by a player or download.
    private var issued: [Reference] = []
    private var transfers = 0

    private var recent: [Key: Clip] = [:]
    private var order: [Key] = []
    private var pending: [Key: (UUID, Task<Clip, Error>)] = [:]

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func remember(_ clip: Clip, for key: Key, retainInLRU: Bool = true) {
        issued.removeAll { $0.clip == nil }
        let ref = Reference(clip)
        issued.append(ref)
        living[key] = ref
        if retainInLRU {
            recent[key] = clip
            touch(key)
        }
    }

    private func baseName(_ key: Key) -> String {
        let raw = [key.scope, key.platform, String(key.trackID), key.quality.rawValue, key.scripts.joined(separator: "+")]
            .joined(separator: "|")
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in raw.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return String(hash, radix: 16)
    }

    private func storedClip(_ key: Key) -> Clip? {
        let base = baseName(key)
        let metaURL = directory.appendingPathComponent(base + ".json")
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(StoredMeta.self, from: data) else { return nil }
        let ext = meta.descriptor.identity.format == .flac ? "flac"
            : meta.descriptor.identity.format == .m4a ? "m4a" : "mp3"
        let audioURL = directory.appendingPathComponent(base + "." + ext)
        guard FileManager.default.fileExists(atPath: audioURL.path) else { return nil }
        let clip = Clip(url: audioURL, descriptor: meta.descriptor, script: meta.script,
                        platform: meta.platform, persists: true)
        remember(clip, for: key)
        return clip
    }

    private func persist(_ clip: Clip, as key: Key, into directory: URL) throws {
        let base = baseName(key)
        let ext = clip.descriptor.identity.format == .flac ? "flac"
            : clip.descriptor.identity.format == .m4a ? "m4a" : "mp3"
        let audioURL = directory.appendingPathComponent(base + "." + ext)
        try? FileManager.default.removeItem(at: audioURL)
        try FileManager.default.copyItem(at: clip.url, to: audioURL)
        let meta = StoredMeta(descriptor: clip.descriptor, script: clip.script, platform: clip.platform)
        try JSONEncoder().encode(meta).write(to: directory.appendingPathComponent(base + ".json"))
    }

    func acquire(_ key: Key, replace: Bool = false, allowDiskCache: Bool = true,
                 fetch: (@Sendable (URL) async throws -> Clip)?) async throws -> Clip? {
        if !replace {
            if let (id, task) = pending[key] { return try await complete(key, id: id, allowDiskCache: allowDiskCache, task: task) }
            if let clip = living[key]?.clip, FileManager.default.fileExists(atPath: clip.url.path) {
                if allowDiskCache, recent[key] != nil { touch(key) }
                return clip
            }
            if allowDiskCache, let clip = storedClip(key) { return clip }
        }
        guard let fetch else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let folder = directory
        let id = UUID()
        transfers += 1
        defer { transfers -= 1 }
        let task = Task { try await fetch(folder) }
        pending[key] = (id, task)
        return try await complete(key, id: id, allowDiskCache: allowDiskCache, task: task)
    }

    private func complete(_ key: Key, id: UUID, allowDiskCache: Bool, task: Task<Clip, Error>) async throws -> Clip {
        let result = await task.result
        if pending[key]?.0 == id {
            pending[key] = nil
            if case .success(let clip) = result {
                living = living.filter { $0.value.clip != nil }
                remember(clip, for: key, retainInLRU: allowDiskCache)
                if allowDiskCache {
                    try? persist(clip, as: key, into: directory)
                    while order.count > 1 && (order.count > 6 || recent.values.reduce(Int64(0), { $0 + $1.descriptor.byteCount }) > 600 * 1024 * 1024) {
                        let evicted = order.removeFirst()
                        if let clip = recent[evicted], clip.persists {
                            let base = baseName(evicted)
                            try? FileManager.default.removeItem(at: clip.url)
                            try? FileManager.default.removeItem(at: directory.appendingPathComponent(base + ".json"))
                        }
                        recent[evicted] = nil
                    }
                }
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    enum ClearResult { case busy, cleared, inUse }

    /// 歌曲已转存为本地离线下载后，清理该曲在自定义音源缓存目录下的副本，避免占用双份空间。
    func evict(trackID: Int) {
        let fm = FileManager.default
        let matchingKeys = Set(recent.keys.filter { $0.trackID == trackID })
            .union(living.keys.filter { $0.trackID == trackID })
            .union(order.filter { $0.trackID == trackID })
        for key in matchingKeys {
            let base = baseName(key)
            for ext in ["flac", "m4a", "mp3", "json"] {
                try? fm.removeItem(at: directory.appendingPathComponent(base + "." + ext))
            }
            if let clip = recent.removeValue(forKey: key) ?? living[key]?.clip {
                try? fm.removeItem(at: clip.url)
            }
            living[key] = nil
        }
        order.removeAll { $0.trackID == trackID }
        issued.removeAll { $0.clip == nil }

        // 兜底清理历史启动落盘、尚未载入内存索引的同曲缓存文件。
        if let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file),
                      let meta = try? JSONDecoder().decode(StoredMeta.self, from: data),
                      meta.descriptor.identity.trackID == trackID else { continue }
                let stem = file.deletingPathExtension().lastPathComponent
                try? fm.removeItem(at: file)
                for ext in ["flac", "m4a", "mp3"] {
                    try? fm.removeItem(at: directory.appendingPathComponent(stem + "." + ext))
                }
            }
        }
    }

    /// User-initiated only. Include old sessions and orphaned files, not just the LRU.
    func clearUnused() throws -> ClearResult {
        guard transfers == 0 else { return .busy }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return .cleared }
        let root = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard root.isDirectory == true, root.isSymbolicLink != true else {
            throw CocoaError(.fileReadNoPermission)
        }

        // Drop cache ownership first. Weak references now identify external readers.
        recent.removeAll()
        order.removeAll()
        living = living.filter { $0.value.clip != nil }
        issued.removeAll { $0.clip == nil }
        let active = Set(issued.compactMap { $0.clip?.url.lastPathComponent })
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        var retained = false
        for file in files {
            let stem = file.deletingPathExtension().lastPathComponent
            let hashed = (1...16).contains(stem.count) && stem.allSatisfy { $0.isHexDigit }
            let audio = ["mp3", "m4a", "flac"].contains(file.pathExtension)
            guard (hashed && file.pathExtension == "json") ||
                    (audio && (hashed || UUID(uuidString: stem) != nil)) else { continue }
            if active.contains(file.lastPathComponent) { retained = true; continue }
            do {
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                try fm.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            }
        }
        return retained ? .inUse : .cleared
    }

    private func touch(_ key: Key) {
        order.removeAll { $0 == key }
        order.append(key)
    }
}
