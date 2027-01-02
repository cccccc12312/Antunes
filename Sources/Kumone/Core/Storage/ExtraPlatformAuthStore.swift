import Combine
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

/// 酷狗音乐 / 汽水音乐 / 波点音乐 的统一多账号存储与激活管理器。
/// 与 `AccountStore`（网易云）和 `QQMusicAuth`（QQ 音乐）共享全局 5 槽位池（允许单平台多账号），
/// 并严格保持任意时刻仅 1 个账号处于激活态、按账号独立隔离板块配置与离线下载目录。
@MainActor
final class ExtraPlatformAuthStore: ObservableObject {
    static let shared = ExtraPlatformAuthStore()

    struct SavedAccountSummary: Identifiable, Equatable {
        let id: String              // "<prefix>:<userID>", e.g. "kg:12345"
        let platform: MusicPlatform // .kugou | .qishui | .bodian
        let userID: String
        let nickname: String
        let vipBadge: String
        let avatarURL: String
    }

    private struct SavedRecord: Codable, Equatable {
        let id: String
        let platform: MusicPlatform
        let userID: String
        var nickname: String
        var vipBadge: String
        var avatarURL: String
        var credentials: [String: String]
    }

    enum AuthError: LocalizedError {
        case unsupportedPlatform
        case missingIdentity
        case accountLimitReached
        case accountNotFound
        case cannotRemoveActive
        case saveFailed

        var errorDescription: String? {
            switch self {
            case .unsupportedPlatform: return "不支持的平台类型"
            case .missingIdentity: return "未读取到有效的账号标识，请重新登录"
            case .accountLimitReached: return AccountSlotPolicy.limitReachedMessage
            case .accountNotFound: return "未找到已保存的账号"
            case .cannotRemoveActive: return "请先切换或退出当前账号"
            case .saveFailed: return "账号登录状态保存失败"
            }
        }
    }

    private static let keychainService = "com.antunes.extraplatforms"
    private static let savedAccountsAccount = "saved-extra-accounts.v1"
    private static let activeIDKey = "antunes.extraplatforms.activeID.v1"

    @Published private(set) var activePlatform: MusicPlatform? = nil
    @Published private(set) var activeAccountID: String = ""
    @Published private(set) var userID: String = ""
    @Published private(set) var nickname: String = ""
    @Published private(set) var vipBadge: String = ""
    @Published private(set) var avatarURL: String = ""
    @Published private(set) var savedAccounts: [SavedAccountSummary] = []

    var isLoggedIn: Bool { activePlatform != nil && !activeAccountID.isEmpty }

    var activeOfflineScope: String? {
        guard isLoggedIn else { return nil }
        return activeAccountID
    }

    /// 供 `AccountStore` 展示与曲库隔离使用的合成 `UserProfile`（稳定正整数 userId）。
    var syntheticProfile: UserProfile? {
        guard let platform = activePlatform, !userID.isEmpty else { return nil }
        let uid = PlatformMusicAPI.identifier(provider: platform, kind: "user", value: userID)
        let vip = (!vipBadge.isEmpty && vipBadge != "非会员" && vipBadge != "普通会员") ? 11 : 0
        let existingProfile = AccountStore.shared.profile
        let savedAvatar = existingProfile?.userId == uid ? (existingProfile?.avatarUrl ?? "") : ""
        let credentialAvatar = records.first(where: { $0.id == activeAccountID })?.credentials["avatar"] ?? ""
        let payload: [String: Any] = [
            "userId": uid,
            "nickname": nickname.isEmpty ? "\(platform.displayName)用户" : nickname,
            // 资料接口偶发超时或返回不含头像的载荷时，沿用该账号上一次
            // 成功保存的头像，不让头部从真实图片突然退回音符占位图。
            "avatarUrl": avatarURL.isEmpty ? (credentialAvatar.isEmpty ? savedAvatar : credentialAvatar) : avatarURL,
            "signature": records.first(where: { $0.id == activeAccountID })?.credentials["signature"] ?? "",
            "vipType": vip,
        ]
        return try? PlatformMusicAPI.decode(UserProfile.self, payload)
    }

    private var records: [SavedRecord] = []
    private var lastMembershipRefresh = Date.distantPast
    private let defaults = UserDefaults.standard

    private init() {
        records = Self.loadRecordsFromKeychain()
        let savedActive = defaults.string(forKey: Self.activeIDKey) ?? ""
        if !savedActive.isEmpty, let rec = records.first(where: { $0.id == savedActive }) {
            restorePlatformClient(rec)
            activeAccountID = rec.id
            activePlatform = rec.platform
            Theme.activePlatform = rec.platform
        } else {
            activeAccountID = ""
            activePlatform = nil
        }
        publishState()
        if isLoggedIn {
            let membershipAccountID = activeAccountID
            Task { await self.refreshMembership(for: membershipAccountID) }
            // 曲库恢复统一由 AccountStore.bootstrap() 启动。
            // 这里曾经额外启动一份 activateExtraPlatformProfile，
            // 两次激活会互相递增 bootstrapGeneration，并同时刷新汽水曲库；
            // 先返回的那份被丢弃，后返回的那份一旦拿到空响应就会覆盖缓存。
        }
    }

    /// 全局已保存账号总数（五大平台共享 5 个槽位）。
    var totalSavedAccountsCount: Int {
        AccountStore.shared.savedAccounts.count + QQMusicAuth.shared.savedAccounts.count + records.count
    }

    func savedPlaybackAccounts() -> [SavedPlaybackAccount] {
        records.compactMap { record in
            guard let platform = ProviderSongSource(rawValue: record.platform.rawValue) else { return nil }
            switch platform {
            case .kugou: guard record.credentials["token"]?.isEmpty == false else { return nil }
            case .bodian: guard BodianMusicAPI.validSession(record.credentials) else { return nil }
            case .qishui: guard QishuiMusicAPI.validSessionID(record.credentials["sessionid"] ?? "") else { return nil }
            default: return nil
            }
            return SavedPlaybackAccount(platform: platform, id: record.id,
                                        isMember: SavedPlaybackAccount.memberBadge(record.vipBadge), credentials: record.credentials)
        }
    }


    func savedAccounts(for platform: MusicPlatform) -> [SavedAccountSummary] {
        savedAccounts.filter { $0.platform == platform }
    }

    func saveAndActivate(
        platform: MusicPlatform,
        credentials: [String: String],
        nickname incomingNickname: String? = nil,
        avatarURL incomingAvatar: String? = nil,
        vipBadge incomingVip: String? = nil
    ) async throws {
        guard platform.isExtraPlatform else { throw AuthError.unsupportedPlatform }
        let uid = Self.extractUserID(platform: platform, credentials: credentials)
        guard !uid.isEmpty else { throw AuthError.missingIdentity }

        let accountID = "\(platform.scopePrefix):\(uid)"
        let resolvedName = (incomingNickname?.isEmpty == false ? incomingNickname : credentials["nickname"])
            ?? "\(platform.displayName)用户"
        let resolvedAvatar = (incomingAvatar?.isEmpty == false ? incomingAvatar : credentials["avatar"]) ?? ""
        let resolvedVip = (incomingVip?.isEmpty == false ? incomingVip : Self.extractVipBadge(platform: platform, credentials: credentials)) ?? ""

        let record = SavedRecord(
            id: accountID,
            platform: platform,
            userID: uid,
            nickname: resolvedName,
            vipBadge: resolvedVip,
            avatarURL: resolvedAvatar,
            credentials: credentials
        )

        var next = records
        if let idx = next.firstIndex(where: { $0.id == accountID }) {
            next[idx] = record
        } else {
            let otherCount = AccountStore.shared.savedAccounts.count + QQMusicAuth.shared.savedAccounts.count
            guard next.count + otherCount < AccountSlotPolicy.maxAccounts else {
                throw AuthError.accountLimitReached
            }
            next.append(record)
        }

        guard Self.saveRecordsToKeychain(next) else { throw AuthError.saveFailed }

        // 互斥停用网易云和 QQ 音乐（不注销服务端会话，保留其槽位）
        AccountStore.shared.deactivateForSwitch()
        QQMusicAuth.shared.deactivateForSwitch()
        PlayerService.shared.suspendForAccountChange()
        MusicProviderContext.shared.bump()

        records = next
        activeAccountID = accountID
        activePlatform = platform
        defaults.set(accountID, forKey: Self.activeIDKey)
        restorePlatformClient(record)
        Theme.activePlatform = platform
        HomeFeedBlock.enablePlatformForNewAccount(platform)
        publishState()

        let scope = AccountStore.shared.offlineScope
        DownloadManager.shared.activate(accountScope: scope)
        #if os(iOS)
        SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
        #endif
        await AccountStore.shared.activateExtraPlatformProfile(syntheticProfile)
        NotificationCenter.default.post(name: .extraPlatformDidUpdate, object: platform)

        // 后台异步刷新会员状态
        Task { await self.refreshMembership(for: accountID) }
    }

    func switchAccount(_ id: String) async throws {
        guard id != activeAccountID else { return }
        guard let record = records.first(where: { $0.id == id }) else {
            throw AuthError.accountNotFound
        }
        AccountStore.shared.deactivateForSwitch()
        QQMusicAuth.shared.deactivateForSwitch()
        PlayerService.shared.suspendForAccountChange()
        MusicProviderContext.shared.bump()

        activeAccountID = record.id
        activePlatform = record.platform
        defaults.set(record.id, forKey: Self.activeIDKey)
        restorePlatformClient(record)
        Theme.activePlatform = record.platform
        publishState()

        let scope = AccountStore.shared.offlineScope
        DownloadManager.shared.activate(accountScope: scope)
        #if os(iOS)
        SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
        #endif
        await AccountStore.shared.activateExtraPlatformProfile(syntheticProfile)
        NotificationCenter.default.post(name: .extraPlatformDidUpdate, object: record.platform)

        Task { await self.refreshMembership(for: record.id) }
    }

    func removeSavedAccount(_ id: String) throws {
        guard id != activeAccountID else { throw AuthError.cannotRemoveActive }
        let next = records.filter { $0.id != id }
        guard Self.saveRecordsToKeychain(next) else { throw AuthError.saveFailed }
        records = next
        publishState()
    }

    func deactivateForSwitch() {
        guard isLoggedIn else { return }
        let prevPlatform = activePlatform
        activeAccountID = ""
        activePlatform = nil
        defaults.set("", forKey: Self.activeIDKey)
        if let prevPlatform, Theme.activePlatform == prevPlatform {
            Theme.activePlatform = .netease
        }
        MusicProviderContext.shared.bump()
        publishState()
    }

    func logout() {
        let currentID = activeAccountID
        let currentPlatform = activePlatform
        let next = records.filter { $0.id != currentID }
        _ = Self.saveRecordsToKeychain(next)
        records = next
        activeAccountID = ""
        activePlatform = nil
        defaults.set("", forKey: Self.activeIDKey)

        if let currentPlatform {
            switch currentPlatform {
            case .kugou: KugouMusicAuth.shared.logout()
            case .qishui: try? QishuiMusicAPI.shared.logout()
            case .bodian: try? BodianMusicAPI.shared.logout()
            case .spotify: SpotifyMusicAPI.shared.logout()
            case .appleMusic: AppleMusicAPI.shared.logout()
            case .netease, .qq: break
            }
            if Theme.activePlatform == currentPlatform {
                Theme.activePlatform = .netease
            }
        }
        MusicProviderContext.shared.bump()
        PlayerService.shared.suspendForAccountChange()
        publishState()

        Task { @MainActor in
            await AccountStore.shared.activateExtraPlatformProfile(nil)
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
        NotificationCenter.default.post(name: .extraPlatformDidUpdate, object: nil)
    }

    private func restorePlatformClient(_ record: SavedRecord) {
        switch record.platform {
        case .kugou:
            KugouMusicAuth.shared.restore(record.credentials)
        case .qishui:
            try? QishuiMusicAPI.shared.restore(record.credentials)
        case .bodian:
            try? BodianMusicAPI.shared.restore(record.credentials)
        case .spotify:
            try? SpotifyMusicAPI.shared.restore(record.credentials)
        case .appleMusic:
            AppleMusicAPI.shared.restore(record.credentials)
        case .netease, .qq:
            break
        }
    }

    func refreshActiveProfile() async {
        let id = activeAccountID
        guard let rec = records.first(where: { $0.id == id }) else { return }
        let result: (nickname: String?, avatar: String?)
        switch rec.platform {
        case .kugou:
            result = await KugouMusicAPI.shared.refreshedProfile(credentials: rec.credentials)
        case .bodian:
            result = await BodianMusicAPI.shared.refreshedProfile(credentials: rec.credentials)
        case .spotify:
            result = await SpotifyMusicAPI.shared.refreshedProfile(credentials: rec.credentials)
        case .appleMusic:
            let amRes = await AppleMusicAPI.shared.refreshedProfile(credentials: rec.credentials)
            result = (amRes.nickname, amRes.avatarURL)
            if let updatedCreds = amRes.updatedCredentials,
               !Task.isCancelled, id == activeAccountID,
               let idx = records.firstIndex(where: { $0.id == id }),
               records[idx].credentials == rec.credentials {
                var next = records
                next[idx].credentials = updatedCreds
                let name = (amRes.nickname ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let avatar = amRes.avatarURL ?? ""
                let badge = updatedCreds["vipBadge"] ?? ""
                if !name.isEmpty { next[idx].nickname = name }
                if !avatar.isEmpty { next[idx].avatarURL = avatar }
                next[idx].vipBadge = badge
                if Self.saveRecordsToKeychain(next) {
                    records = next
                    publishState()
                    if let updated = syntheticProfile, AccountStore.shared.profile?.userId == updated.userId {
                        AccountStore.shared.profile = updated
                    }
                }
                return
            }
        case .qishui:
            guard let info = try? await QishuiMusicAPI.shared.profile(credentials: rec.credentials),
                  QishuiMusicAPI.string(info["id"]) == rec.userID else { return }
            result = (QishuiMusicAPI.string(info["nickname"] ?? info["name"]), QishuiMusicAPI.profileAvatar(info))
        case .netease, .qq:
            return
        }
        guard !Task.isCancelled, id == activeAccountID,
              let idx = records.firstIndex(where: { $0.id == id }),
              records[idx].credentials == rec.credentials else { return }
        let name = (result.nickname ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let avatar = result.avatar ?? ""
        var next = records
        if !name.isEmpty { next[idx].nickname = name }
        if !avatar.isEmpty { next[idx].avatarURL = avatar }
        guard next[idx].nickname != rec.nickname || next[idx].avatarURL != rec.avatarURL,
              Self.saveRecordsToKeychain(next) else { return }
        records = next
        publishState()
        if let updated = syntheticProfile, AccountStore.shared.profile?.userId == updated.userId {
            AccountStore.shared.profile = updated
        }
    }

    /// 按需刷新所有已保存账号的会员状态（酷狗/汽水/波点）。
    /// 只在登录、激活、切换时刷一次的话，第一次若失败（网络抖动、token 还没落盘）
    /// 徽章会一直停在空值——打开「我的 / 账号」时再补一次，和 Coda 的 refreshMemberships() 对齐。
    func refreshMemberships(minInterval: TimeInterval = 300) async {
        let now = Date()
        guard now.timeIntervalSince(lastMembershipRefresh) >= minInterval else { return }
        lastMembershipRefresh = now
        for rec in records where rec.platform == .kugou || rec.platform == .qishui || rec.platform == .bodian {
            await refreshMembership(for: rec.id)
        }
    }

    private func refreshMembership(for id: String) async {
        guard let idx = records.firstIndex(where: { $0.id == id }) else { return }
        let rec = records[idx]
        let membership: MusicMembership
        do {
            switch rec.platform {
            case .kugou:
                membership = try await KugouMusicAPI.shared.membershipStatus(credentials: rec.credentials)
            case .qishui:
                membership = try await QishuiMusicAPI.shared.membership(credentials: rec.credentials)
            case .bodian:
                membership = try await BodianMusicAPI.shared.membership(credentials: rec.credentials)
            case .spotify, .appleMusic, .netease, .qq:
                return
            }
        } catch {
            return
        }
        guard membership != .unknown,
              let currentIdx = records.firstIndex(where: { $0.id == id }),
              records[currentIdx].credentials == rec.credentials else { return }
        let badge = L(membership.rawValue)
        if records[currentIdx].vipBadge != badge {
            records[currentIdx].vipBadge = badge
            _ = Self.saveRecordsToKeychain(records)
            publishState()
            if id == activeAccountID, let updated = syntheticProfile,
               AccountStore.shared.profile?.userId == updated.userId {
                AccountStore.shared.profile = updated
            }
        }
    }

    private func publishState() {
        // 凭证被清掉的账号就是「已经被自动退出」的那批：标记后列表上提示重新登录。
        for record in records {
            if record.credentials.isEmpty {
                AccountSessionHealth.markExpired(platform: record.platform, id: record.userID)
            } else {
                AccountSessionHealth.clearExpired(platform: record.platform, id: record.userID)
            }
        }
        savedAccounts = records.map {
            SavedAccountSummary(
                id: $0.id,
                platform: $0.platform,
                userID: $0.userID,
                nickname: $0.nickname,
                vipBadge: $0.vipBadge,
                avatarURL: $0.avatarURL
            )
        }
        if let active = records.first(where: { $0.id == activeAccountID }) {
            activePlatform = active.platform
            userID = active.userID
            nickname = active.nickname
            vipBadge = active.vipBadge
            // 老版本保存的汽水记录可能只有登录凭证里的 avatar，
            // 或资料刷新曾留下空头像字段；只要任一处仍有地址就不要退回占位图。
            avatarURL = active.avatarURL.isEmpty ? (active.credentials["avatar"] ?? "") : active.avatarURL
        } else {
            activePlatform = nil
            userID = ""
            nickname = ""
            vipBadge = ""
            avatarURL = ""
        }
    }

    nonisolated static func extractUserID(platform: MusicPlatform, credentials: [String: String]) -> String {
        switch platform {
        case .kugou:
            return (credentials["userid"] ?? credentials["user_id"] ?? "").filter(\.isNumber)
        case .qishui:
            return (credentials["user_id"] ?? credentials["userid"] ?? credentials["uid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .bodian:
            return (credentials["userid"] ?? credentials["uid"] ?? "").filter(\.isNumber)
        case .spotify:
            return (credentials["userid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .appleMusic:
            let uid = (credentials["userid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !uid.isEmpty { return uid }
            let tok = (credentials["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return tok.isEmpty ? "" : String(tok.prefix(40))
        case .netease, .qq:
            return ""
        }
    }

    private static func extractVipBadge(platform: MusicPlatform, credentials: [String: String]) -> String {
        switch platform {
        case .kugou:
            let vip = Int(credentials["vipType"] ?? credentials["vip_type"] ?? "0") ?? 0
            return vip > 0 ? "VIP" : ""
        case .appleMusic:
            return (credentials["vipBadge"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .qishui, .bodian, .spotify, .netease, .qq:
            return ""
        }
    }

    // MARK: - Keychain Persistence

    private static func keychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: savedAccountsAccount,
        ]
    }

    private static func loadRecordsFromKeychain() -> [SavedRecord] {
        var q = keychainQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let decoded = try? JSONDecoder().decode([SavedRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveRecordsToKeychain(_ list: [SavedRecord]) -> Bool {
        guard let data = try? JSONEncoder().encode(list) else { return false }
        let q = keychainQuery()
        let attrs = [kSecValueData as String: data]
        var status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    // MARK: - Local Playlist Beautification (Cover & Description)

    static let localBeautifyNotice = "由于官方歌单暂不支持修改封面和简介，但仍您可在以下用户名旁的箭头处修改封面和简介，您上传的封面和简介仅留存用作个人的歌单美化"

    private var beautifyScopeKey: String {
        (activeOfflineScope ?? "extra").replacingOccurrences(of: ":", with: "_")
    }

    private func localDescKey(playlistID: Int) -> String {
        "antunes.extra.localDesc.v1.\(beautifyScopeKey).\(playlistID)"
    }

    func localPlaylistDescription(playlistID: Int) -> String? {
        UserDefaults.standard.string(forKey: localDescKey(playlistID: playlistID))
    }

    func saveLocalPlaylistDescription(playlistID: Int, description: String) {
        UserDefaults.standard.set(description, forKey: localDescKey(playlistID: playlistID))
    }

    private static var customCoversDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AntunesExtraCovers", isDirectory: true)
    }

    private func localCoverFileURL(playlistID: Int) -> URL {
        Self.customCoversDir.appendingPathComponent("\(beautifyScopeKey)_\(playlistID).jpg")
    }

    func localPlaylistCoverURL(playlistID: Int) -> String? {
        let url = localCoverFileURL(playlistID: playlistID)
        return FileManager.default.fileExists(atPath: url.path) ? url.absoluteString : nil
    }

    func saveLocalPlaylistCover(playlistID: Int, jpeg: Data) throws -> String {
        let dir = Self.customCoversDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = localCoverFileURL(playlistID: playlistID)
        try jpeg.write(to: target, options: .atomic)
        // Append timestamp query so SwiftUI CachedAsyncImage reloads immediately.
        return target.absoluteString + "?t=\(Int(Date().timeIntervalSince1970))"
    }

    func defaultLocalCoverURL() -> URL? {
        let dir = Self.customCoversDir
        let fileURL = dir.appendingPathComponent("extra-default-v1.png")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        #if canImport(UIKit)
        let size = CGSize(width: 800, height: 800)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 12
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 32, weight: .regular),
                .foregroundColor: UIColor(white: 0.42, alpha: 1.0),
                .paragraphStyle: paragraph,
            ]
            let text = Self.localBeautifyNotice as NSString
            let insetX: CGFloat = 96
            let maxRect = CGSize(width: size.width - insetX * 2, height: size.height * 0.5)
            let bounds = text.boundingRect(
                with: maxRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs,
                context: nil
            )
            let y = (size.height * 0.42) - (bounds.height / 2)
            let drawRect = CGRect(x: insetX, y: max(80, y), width: size.width - insetX * 2, height: ceil(bounds.height) + 8)
            text.draw(in: drawRect, withAttributes: attrs)
        }
        if let png = img.pngData() {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? png.write(to: fileURL, options: .atomic)
            return fileURL
        }
        #endif
        return nil
    }

    func resolvePlaylistCoverURL(playlistID: Int, remoteURL: String?, isOwned: Bool) -> String {
        if let local = localPlaylistCoverURL(playlistID: playlistID) {
            return local
        }
        let remote = (remoteURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !remote.isEmpty {
            return remote
        }
        if isOwned, let placeholder = defaultLocalCoverURL() {
            return placeholder.absoluteString
        }
        return ""
    }
}

// MARK: - 登录数据搬运

extension ExtraPlatformAuthStore {
    /// 供登录数据导入校验：凭证里解析出的账号标识。
    nonisolated static func transferUserID(platform: MusicPlatform, credentials: [String: String]) -> String {
        extractUserID(platform: platform, credentials: credentials)
    }
}

@MainActor
extension ExtraPlatformAuthStore {
    /// 登录数据导出：本机保存的全部酷狗 / 汽水 / 波点账号。
    func loginTransferRecords() -> [LoginTransferAccount] {
        records
            .filter { $0.platform.isExtraPlatform }
            .map { record in
                LoginTransferAccount(platform: record.platform, userID: record.userID,
                                     nickname: record.nickname,
                                     avatarURL: record.avatarURL.isEmpty ? nil : record.avatarURL,
                                     vipBadge: record.vipBadge, credentials: record.credentials)
            }
    }

    /// 登录数据导入：只补新账号，不切换当前会话；返回新增数量。
    @discardableResult
    func importLoginTransfer(_ incoming: [LoginTransferAccount]) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        var next = records
        let existing = Set(next.map(\.id))
        var added = 0
        for item in incoming where item.platform.isExtraPlatform {
            let accountID = "\(item.platform.scopePrefix):\(item.userID)"
            guard !item.userID.isEmpty,
                  !existing.contains(accountID),
                  Self.transferUserID(platform: item.platform, credentials: item.credentials) == item.userID
            else { continue }
            let otherCount = next.count + AccountStore.shared.savedAccounts.count + QQMusicAuth.shared.savedAccounts.count
            guard otherCount < AccountSlotPolicy.maxAccounts else { throw LoginTransferService.Failure.limit }
            next.append(SavedRecord(id: accountID, platform: item.platform, userID: item.userID,
                                    nickname: item.nickname, vipBadge: item.vipBadge ?? "",
                                    avatarURL: item.avatarURL ?? "", credentials: item.credentials))
            added += 1
        }
        if added > 0 {
            guard Self.saveRecordsToKeychain(next) else { throw AuthError.saveFailed }
            records = next
            publishState()
        }
        return added
    }
}
