import CryptoKit
import Foundation
import Security

/// 支持的七大音乐平台（网易云、QQ 音乐、酷狗音乐、汽水音乐、波点音乐、Spotify、Apple Music）。
enum MusicPlatform: String, Codable, CaseIterable, Identifiable, Sendable {
    case netease
    case qq
    case kugou
    case qishui
    case bodian
    case spotify
    case appleMusic = "applemusic"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .netease: return String(localized: "网易云音乐", bundle: AppLanguage.bundle)
        case .qq: return String(localized: "QQ 音乐", bundle: AppLanguage.bundle)
        case .kugou: return String(localized: "酷狗音乐", bundle: AppLanguage.bundle)
        case .qishui: return String(localized: "汽水音乐", bundle: AppLanguage.bundle)
        case .bodian: return String(localized: "波点音乐", bundle: AppLanguage.bundle)
        case .spotify: return "Spotify"
        case .appleMusic: return "Apple Music"
        }
    }

    var shortBadge: String {
        switch self {
        case .netease: return String(localized: "网易云", bundle: AppLanguage.bundle)
        case .qq: return String(localized: "QQ 音乐", bundle: AppLanguage.bundle)
        case .kugou: return String(localized: "酷狗", bundle: AppLanguage.bundle)
        case .qishui: return String(localized: "汽水", bundle: AppLanguage.bundle)
        case .bodian: return String(localized: "波点", bundle: AppLanguage.bundle)
        case .spotify: return "Spotify"
        case .appleMusic: return "Apple"
        }
    }

    var scopePrefix: String {
        switch self {
        case .netease: return "ne"
        case .qq: return "qq"
        case .kugou: return "kg"
        case .qishui: return "qs"
        case .bodian: return "bd"
        case .spotify: return "sp"
        case .appleMusic: return "am"
        }
    }

    var isExtraPlatform: Bool {
        switch self {
        case .kugou, .qishui, .bodian, .spotify, .appleMusic: return true
        case .netease, .qq: return false
        }
    }

    /// 是否提供官方音频流（Spotify / Apple Music 仅同步曲库与歌词，播放自动走借源或自定义音源）。
    var hasOfficialAudioStream: Bool {
        self != .spotify && self != .appleMusic
    }

    /// LX 自定义音源用的平台代号（wy/tx/kg/kw/mg/qs/qsvip）。kw、mg 没有对应的官方账号，
    /// 因此返回 nil，音质名退回通用叫法。
    init?(lxKey: String) {
        switch lxKey.lowercased() {
        case "wy": self = .netease
        case "tx": self = .qq
        case "kg": self = .kugou
        case "qs", "qsvip": self = .qishui
        default: return nil
        }
    }

    /// 账号 scope 前缀（`ne:` / `qq:` / `kg:` / `qs:` / `bd:` / `sp:`）。
    init?(scope: String) {
        let prefix = scope.split(separator: ":", maxSplits: 1).first.map(String.init) ?? scope
        switch prefix {
        case "ne": self = .netease
        case "qq": self = .qq
        case "kg": self = .kugou
        case "qs": self = .qishui
        case "bd": self = .bodian
        case "sp": self = .spotify
        case "am": self = .appleMusic
        default: return nil
        }
    }

    /// 借源播放时 native 给的短名（「网易云」「QQ音乐」…）反查平台。
    init?(displayTag: String) {
        switch displayTag {
        case "网易云", "网易云音乐", "NetEase", "NetEase Cloud Music": self = .netease
        case "QQ音乐", "QQ 音乐", "QQ Music": self = .qq
        case "酷狗", "酷狗音乐", "KuGou", "KuGou Music": self = .kugou
        case "汽水", "汽水音乐", "Soda", "Soda Music", "Qishui", "Qishui Music": self = .qishui
        case "波点", "波点音乐", "Bodian", "Bodian Music": self = .bodian
        case "Spotify": self = .spotify
        case "Apple", "Apple Music", "AM": self = .appleMusic
        default: return nil
        }
    }

    /// 与 `ProviderSongSource` 互转：两套枚举取值一致，用来兼容旧的 provider 接口。
    var source: ProviderSongSource { ProviderSongSource(rawValue: rawValue) ?? .netease }
}

/// 统一多账号槽位策略：五大平台共享 5 个槽位，允许同一平台重复登录多个账号。
enum AccountSlotPolicy {
    static let maxAccounts = 10
    static let limitReachedMessage = "最多保存十个账号，请先移除一个"
}

enum MusicProviderError: LocalizedError {
    case unsupported, missingTrack, storage(OSStatus)
    var errorDescription: String? {
        switch self {
        case .unsupported: return "当前音乐平台暂不支持此功能"
        case .missingTrack: return "歌曲来源信息已失效，请重新加载歌单或搜索"
        case .storage(let code): return "账号凭证保存失败（\(code)）"
        }
    }
}

/// Coda 兼容层：供酷狗 / 汽水 / 波点协议在 Keychain 中安全读写设备 ID 与会话凭证。
final class ProviderCredentialDefaults: @unchecked Sendable {
    static let shared = ProviderCredentialDefaults()
    private let service = "com.antunes.music-accounts"
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
    }
    private(set) var lastError: OSStatus?

    #if os(macOS)
    private let credentialLock = NSRecursiveLock()
    private var cachedCredentials: [String: Data] = [:]
    private var attemptedReads: Set<String> = []
    #endif

    func data(forKey key: String) -> Data? {
        #if os(macOS)
        credentialLock.lock()
        defer { credentialLock.unlock() }
        if attemptedReads.contains(key) { return cachedCredentials[key] }
        #endif
        var q = query
        q[kSecAttrAccount as String] = key
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        lastError = status == errSecSuccess ? nil : status
        let data = status == errSecSuccess ? result as? Data : nil
        #if os(macOS)
        attemptedReads.insert(key)
        cachedCredentials[key] = data
        #endif
        return data
    }

    func dictionary(forKey key: String) -> [String: Any]? {
        guard let data = data(forKey: key) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func string(forKey key: String) -> String? {
        data(forKey: key).flatMap { String(data: $0, encoding: .utf8) }
    }

    @discardableResult
    func set(_ value: Any, forKey key: String) -> Bool {
        #if os(macOS)
        credentialLock.lock()
        defer { credentialLock.unlock() }
        #endif
        let data: Data?
        if let bytes = value as? Data { data = bytes }
        else if let text = value as? String { data = Data(text.utf8) }
        else { data = try? JSONSerialization.data(withJSONObject: value) }
        guard let data else { return false }
        var q = query
        q[kSecAttrAccount as String] = key
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        lastError = status == errSecSuccess ? nil : status
        #if os(macOS)
        if status == errSecSuccess {
            attemptedReads.insert(key)
            cachedCredentials[key] = data
        }
        #endif
        return status == errSecSuccess
    }

    func removeObject(forKey key: String) {
        #if os(macOS)
        credentialLock.lock()
        defer { credentialLock.unlock() }
        #endif
        var q = query
        q[kSecAttrAccount as String] = key
        let status = SecItemDelete(q as CFDictionary)
        lastError = status == errSecSuccess || status == errSecItemNotFound ? nil : status
        #if os(macOS)
        if status == errSecSuccess || status == errSecItemNotFound {
            attemptedReads.insert(key)
            cachedCredentials[key] = nil
        }
        #endif
    }
}

extension Notification.Name {
    static let kugouLoginDidUpdate = Notification.Name("antunes.kugouLoginDidUpdate")
    static let extraPlatformDidUpdate = Notification.Name("antunes.extraPlatformDidUpdate")
}

extension Data {
    func md5Hex() -> String {
        Insecure.MD5.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}

func providerLocalized(_ chinese: String, _ english: String) -> String {
    AppLanguage.isChinese ? chinese : english
}

typealias MusicProvider = MusicPlatform

enum MusicAccountValidity: String {
    case checking = "验证中…"
    case valid = "有效"
    case invalid = "失效"
    case unknown = "暂无法验证"
}

final class MusicProviderContext: @unchecked Sendable {
    static let shared = MusicProviderContext()
    private let lock = NSLock()
    private var revision = UUID()

    var ticket: UUID { lock.withLock { revision } }

    func bump() {
        lock.withLock { revision = UUID() }
    }

    func check(_ ticket: UUID) throws {
        try Task.checkCancellation()
        guard self.ticket == ticket else { throw CancellationError() }
    }
}

enum PlatformMusicAPI {
    /// 生成确定性、跨进程稳定且严格大于 0 的整数 ID，避免与网易云 / QQ 音乐 ID 冲突。
    nonisolated static func identifier(provider: MusicPlatform, kind: String, value: String) -> Int {
        let digest = SHA256.hash(data: Data("\(provider.rawValue):\(kind):\(value)".utf8))
        let raw = digest.prefix(6).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int((raw & 0x0FFF_FFFF_FFFF) + 10_000_000_000)
    }

    nonisolated static func decode<T: Decodable>(_ type: T.Type, _ jsonObject: Any) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        return try JSONDecoder().decode(type, from: data)
    }
}
