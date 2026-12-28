import Foundation

/// 把下载好的音频在「文件」App 里也放一份：
/// `我的 iPhone/Antunes/<平台>-<用户名>/<歌手 - 歌名>.<ext>`
///
/// 之所以不是复制：音频已经在 Application Support/Offline 里存了一份，
/// 用硬链接（同一卷、几乎零成本）让「文件」里能看到、能导出、能播放，
/// 又不会把占用翻倍。跨卷或文件系统不支持硬链接时回退成复制。
///
/// 目录里放一个 `.antunes-index.json` 记录 `记录 id → 文件名`，
/// 删除下载时靠它把对应文件一起删掉，不用遍历解析文件名。
enum OfflineMirror {
    /// Info.plist 里 `UIFileSharingEnabled` 打开的目录就是 App 的 Documents，
    /// 在「文件」里显示为 App 名（Antunes）。
    static var root: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    /// `<平台>-<用户名>`（未登录归属的「本地聚合」直接作为同级目录名），两段都做文件名清洗。
    static func folderName(platform: String, user: String) -> String {
        let p = sanitize(platform)
        let u = sanitize(user)
        if p == "本地聚合", u.isEmpty { return "本地聚合" }
        let name = u.isEmpty ? "未登录" : u
        return "\(p)-\(name)"
    }

    static func directory(platform: String, user: String) -> URL? {
        guard let root else { return nil }
        let dir = root.appendingPathComponent(folderName(platform: platform, user: user), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 歌名里常见的 `/` `:` 在 APFS 里是非法的，统一换成全角，
    /// 让「文件」里看到的名字和界面上读起来一致。
    static func sanitize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = trimmed.map { ch -> Character in
            switch ch {
            case "/": return "／"
            case ":": return "："
            case "\\": return "＼"
            default: return ch
            }
        }
        let text = String(mapped).replacingOccurrences(of: "\0", with: "")
        return String(text.prefix(80))
    }

    static func fileName(title: String, artist: String, ext: String) -> String {
        let t = sanitize(title).isEmpty ? "未命名" : sanitize(title)
        let a = sanitize(artist)
        let base = a.isEmpty ? t : "\(a) - \(t)"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// 把已落盘的文件链接进镜像目录；同名不同曲时加序号。
    static func expose(_ source: URL, recordID: String, platform: String, user: String,
                       title: String, artist: String, ext: String) {
        guard let dir = directory(platform: platform, user: user) else { return }
        var index = loadIndex(dir)
        let base = fileName(title: title, artist: artist, ext: ext)
        var target = dir.appendingPathComponent(base)
        if let owner = index.first(where: { $0.value == target.lastPathComponent })?.key, owner != recordID {
            target = uniqueURL(in: dir, base: base, recordID: recordID)
        }
        if let old = index[recordID], old != target.lastPathComponent {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(old))
        }
        do {
            if FileManager.default.fileExists(atPath: target.path),
               link(source, to: target) == false {
                return
            } else if !FileManager.default.fileExists(atPath: target.path), link(source, to: target) == false {
                try FileManager.default.copyItem(at: source, to: target)
            }
            index[recordID] = target.lastPathComponent
            saveIndex(dir, index)
        } catch {
            // 镜像失败不影响离线播放本身，界面上仍有声音可听。
        }
    }

    /// 删除下载时清掉镜像：不知道它落在哪个账号目录，扫一遍根目录下的各个文件夹。
    static func remove(recordID: String) {
        guard let root else { return }
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for dir in dirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            var index = loadIndex(dir)
            guard let name = index.removeValue(forKey: recordID) else { continue }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            saveIndex(dir, index)
        }
    }

    // MARK: - 内部

    private static func uniqueURL(in dir: URL, base: String, recordID: String) -> URL {
        let ns = base as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let suffix = String(recordID.prefix(4))
        let name = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
        return dir.appendingPathComponent(name)
    }

    @discardableResult
    private static func link(_ source: URL, to target: URL) -> Bool {
        if FileManager.default.fileExists(atPath: target.path) { return true }
        do {
            try FileManager.default.linkItem(at: source, to: target)
            return true
        } catch {
            return false
        }
    }

    private static func indexURL(_ dir: URL) -> URL {
        dir.appendingPathComponent(".antunes-index.json")
    }

    private static func loadIndex(_ dir: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: indexURL(dir)),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    private static func saveIndex(_ dir: URL, _ map: [String: String]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: indexURL(dir), options: .atomic)
    }
}
