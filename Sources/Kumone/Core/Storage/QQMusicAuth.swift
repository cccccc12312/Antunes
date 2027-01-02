import CommonCrypto
import Foundation
import Security
import WebKit
#if canImport(UIKit)
import UIKit
#endif

/// QQ Music account authentication and multi-account persistence (reverse-engineered from Beans 2.0.3).
/// Shares the unified 3-account slot pool with AccountStore and enforces single-account mutual exclusion.
@MainActor
final class QQMusicAuth: ObservableObject {
    static let shared = QQMusicAuth()

    static let webLoginURL = URL(string: "https://y.qq.com/")!
    static let webLoginUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
    private static let apiUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    private static let identityKeys = ["uin", "p_uin", "wxuin", "wxopenid"]
    private static let credentialKeys = [
        "qm_keyst", "qqmusic_key", "music_key", "musickey",
        "wxskey", "wx_skey", "p_skey", "skey",
    ]
    private static let retainedKeys: Set<String> = [
        "uin", "p_uin", "qqmusic_uin", "wxuin", "wxopenid", "euin", "encryptUin", "encrypt_uin", "str_musicid",
        "qm_keyst", "qqmusic_key", "music_key", "musickey",
        "wxskey", "wx_skey", "p_skey", "skey",
        "pt4_token", "pt2gguin", "pt_login_sig", "pt4_aid",
        "qmusic_st", "pgv_pvid", "pgv_info",
        "ptnick", "nick", "nickname", "logo",
        "login_type", "music_login_type", "tmeLoginType",
        "openid", "unionid", "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn",
        "qqmusic_fromtag", "psrf_qqopenid", "psrf_qqaccess_token",
        "psrf_qqrefresh_token", "psrf_qqunionid", "psrf_musickey_createtime",
    ]
    private static let cookieDomains = ["qq.com", "y.qq.com", "ptlogin2.qq.com"]

    private static let keychainService = "com.antunes.qqmusic"
    private static let savedAccountsKeychainAccount = "saved-accounts.v1"
    private static let legacyCookiesKeychainAccount = "cookies.v1"
    private static let activeUinKey = "antunes.qqmusic.activeUin.v1"
    private static let legacyNickKey = "antunes.qqmusic.nickname.v1"
    private static let legacyUinKey = "antunes.qqmusic.uin.v1"
    private static let legacyVipKey = "antunes.qqmusic.vip.v1"
    private static let legacyAvatarKey = "antunes.qqmusic.avatar.v1"

    struct SavedAccountSummary: Identifiable, Equatable {
        let id: String
        let nickname: String
        let vipBadge: String
        let avatarURL: String
    }

    private struct SavedRecord: Codable, Equatable {
        let uin: String
        var nickname: String
        var vipBadge: String
        var avatarURL: String
        var cookies: [String: String]
    }

    enum AuthError: LocalizedError {
        case missingIdentity(fromWeb: Bool)
        case missingCredential(fromWeb: Bool)
        case accountLimitReached
        case accountNotFound
        case cannotRemoveActive
        case saveFailed

        var errorDescription: String? {
            switch self {
            case .missingIdentity(let fromWeb):
                return fromWeb
                    ? "未读取到 QQ/微信账号标识，请确认网页登录已经完成"
                    : "Cookie 格式或登录态无效，请确认已完整复制"
            case .missingCredential(let fromWeb):
                return fromWeb
                    ? "已读取到账号，但缺少 QQ 音乐登录凭证，请在网页中重新登录后再同步"
                    : "Cookie 格式或登录态无效，请确认已完整复制"
            case .accountLimitReached:
                return AccountSlotPolicy.limitReachedMessage
            case .accountNotFound:
                return "未找到已保存的 QQ 音乐账号"
            case .cannotRemoveActive:
                return "请先切换或退出当前账号"
            case .saveFailed:
                return "QQ 音乐登录状态保存失败"
            }
        }
    }

    @Published private(set) var isLoggedIn = false {
        didSet { Theme.isQQActive = isLoggedIn }
    }
    @Published private(set) var nickname = ""
    @Published private(set) var uin = ""
    @Published private(set) var vipBadge = ""
    @Published private(set) var avatarURL = ""
    @Published private(set) var savedAccounts: [SavedAccountSummary] = []
    @Published private(set) var likedPlaylist: PlaylistSummary?
    @Published private(set) var likedTrackIDs: Set<Int> = []
    @Published private(set) var createdPlaylists: [PlaylistSummary] = []
    @Published private(set) var collectedPlaylists: [PlaylistSummary] = []

    private var records: [SavedRecord] = []
    private var playlistSync: Task<Void, Never>?
    private var activeUin = "" {
        didSet {
            if activeUin != oldValue {
                playlistSync?.cancel()
                playlistSync = nil
                playlistDetailMemoryCache.removeAll()
            }
        }
    }

    private var libraryOffline: Bool {
        let network = DownloadManager.shared.network
        return network.isKnown && !network.connected
    }
    private var trackRegistry: [Int: TrackMeta] = [:]
    private let defaults = UserDefaults.standard
    private static let guidKey = "antunes.qqmusic.guid.v1"

    // MARK: - Official QR Login State
    enum QRChannel: String, CaseIterable, Identifiable {
        case qq = "QQ 扫码"
        case wechat = "微信扫码"
        var id: String { rawValue }
    }

    enum QRScanState: Equatable {
        case waiting
        case scanned
        case success
        case expired
        case error(String)
    }

    private let qrNoRedirectDelegate = QQNoRedirectDelegate()
    private lazy var qrURLSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg, delegate: qrNoRedirectDelegate, delegateQueue: nil)
    }()
    private var qrGeneration = UUID()
    private var qrSig = ""
    private var qrCookies: [String: String] = [:]
    private var qrHandshakeCookies: [HTTPCookie] = []
    private var wxUUID = ""
    private var wxScanned = false

    func trackMeta(for id: Int) -> TrackMeta? {
        trackRegistry[id]
    }

    func registerTrack(id: Int, mid: String, mediaMid: String) {
        guard id > 0, !mid.isEmpty else { return }
        // Sparse playlist snapshots may only know the song MID.
        if mediaMid.isEmpty || mediaMid == mid, let known = trackRegistry[id], known.mid == mid { return }
        trackRegistry[id] = TrackMeta(mid: mid, mediaMid: mediaMid.isEmpty ? mid : mediaMid)
    }

    private func guid() -> String {
        if let existing = defaults.string(forKey: Self.guidKey), !existing.isEmpty {
            return existing
        }
        let generated = String(UInt64.random(in: 1_000_000_000...9_999_999_999))
        defaults.set(generated, forKey: Self.guidKey)
        return generated
    }

    var isActivePlatform: Bool {
        isLoggedIn && !AccountStore.shared.hasAuthCookie
    }

    var displaySummary: String {
        let name = nickname.isEmpty ? Self.defaultNickname(for: uin) : nickname
        return vipBadge.isEmpty ? name : "\(name) · \(vipBadge)"
    }

    var cookieHeader: String {
        guard isLoggedIn, let rec = records.first(where: { $0.uin == activeUin }) else { return "" }
        return Self.buildCookieHeader(rec.cookies)
    }

    private init() {
        if let loaded = Self.loadRecordsFromKeychain() {
            records = loaded
            activeUin = defaults.string(forKey: Self.activeUinKey) ?? ""
        } else if let legacyCookies = Self.loadLegacyCookiesFromKeychain() {
            let legacyUin = defaults.string(forKey: Self.legacyUinKey) ?? Self.extractUin(from: legacyCookies)
            if !legacyUin.isEmpty, !Self.extractIdentity(from: legacyCookies).isEmpty, Self.hasCredential(in: legacyCookies) {
                let rec = SavedRecord(
                    uin: legacyUin,
                    nickname: defaults.string(forKey: Self.legacyNickKey) ?? Self.defaultNickname(for: legacyUin),
                    vipBadge: defaults.string(forKey: Self.legacyVipKey) ?? "",
                    avatarURL: defaults.string(forKey: Self.legacyAvatarKey) ?? "",
                    cookies: legacyCookies
                )
                records = [rec]
                activeUin = legacyUin
                _ = Self.saveRecordsToKeychain(records)
                defaults.set(activeUin, forKey: Self.activeUinKey)
                Self.deleteLegacyCookiesFromKeychain()
            }
        }
        restoreTrackRegistry()
        publishState()
        Theme.isQQActive = isLoggedIn
        Task { @MainActor in
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
    }

    func syncFromWebCookies(_ httpCookies: [HTTPCookie]) async throws {
        var merged: [String: String] = [:]
        for cookie in httpCookies {
            let domain = cookie.domain.lowercased()
            let matched = Self.cookieDomains.contains { domain == $0 || domain.hasSuffix(".\($0)") }
            guard matched else { continue }
            let name = cookie.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = cookie.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !value.isEmpty {
                merged[name] = value
            }
        }
        try await completeLogin(rawCookies: merged, fromWeb: true)
    }

    func importCookieHeader(_ rawHeader: String) async throws {
        let parsed = Self.parseCookieString(rawHeader)
        try await completeLogin(rawCookies: parsed, fromWeb: false)
    }

    func refreshActiveNickname() async {
        let id = activeUin
        guard isLoggedIn, let rec = records.first(where: { $0.uin == id }) else { return }
        async let profileTask = Self.fetchProfile(uin: id, cookieHeader: Self.buildCookieHeader(rec.cookies),
                                                  cookies: rec.cookies, usesFallback: false)
        async let vipTask = Self.fetchVipBadge(uin: id, cookieHeader: Self.buildCookieHeader(rec.cookies), cookies: rec.cookies)
        let (fresh, badge) = await (profileTask, vipTask)
        guard !Task.isCancelled, activeUin == id,
              let idx = records.firstIndex(where: { $0.uin == id }),
              records[idx].cookies == rec.cookies else { return }
        let resolvedVip = !fresh.vipBadge.isEmpty ? fresh.vipBadge : badge
        let nickChanged = !fresh.nickname.isEmpty && records[idx].nickname != fresh.nickname
        let avatarChanged = !fresh.avatarURL.isEmpty && records[idx].avatarURL != fresh.avatarURL
        let vipChanged = !resolvedVip.isEmpty && records[idx].vipBadge != resolvedVip
        guard nickChanged || avatarChanged || vipChanged else { return }
        var next = records
        if nickChanged { next[idx].nickname = fresh.nickname }
        if avatarChanged { next[idx].avatarURL = fresh.avatarURL }
        if vipChanged { next[idx].vipBadge = resolvedVip }
        guard Self.saveRecordsToKeychain(next) else { return }
        records = next
        publishState()
    }

    func switchAccount(_ targetUin: String) async throws {
        guard targetUin != activeUin else { return }
        guard let existing = records.first(where: { $0.uin == targetUin }) else {
            throw AuthError.accountNotFound
        }
        guard !Self.extractIdentity(from: existing.cookies).isEmpty, Self.hasCredential(in: existing.cookies) else {
            // 这份保存的登录已经没有可用凭证：列表上要提示重新登录。
            AccountSessionHealth.markExpired(platform: .qq, id: targetUin)
            throw AuthError.missingCredential(fromWeb: false)
        }
        let header = Self.buildCookieHeader(existing.cookies)
        async let profileTask = Self.fetchProfile(uin: targetUin, cookieHeader: header, cookies: existing.cookies)
        async let vipTask = Self.fetchVipBadge(uin: targetUin, cookieHeader: header, cookies: existing.cookies)
        let (profile, badge) = await (profileTask, vipTask)

        var next = records
        guard let idx = next.firstIndex(where: { $0.uin == targetUin }) else {
            throw AuthError.accountNotFound
        }
        next[idx].nickname = profile.nickname
        next[idx].vipBadge = !profile.vipBadge.isEmpty ? profile.vipBadge : badge
        next[idx].avatarURL = profile.avatarURL

        guard Self.saveRecordsToKeychain(next) else { throw AuthError.saveFailed }
        AccountStore.shared.deactivateForSwitch()
        ExtraPlatformAuthStore.shared.deactivateForSwitch()
        PlayerService.shared.suspendForAccountChange()
        records = next
        activeUin = targetUin
        defaults.set(activeUin, forKey: Self.activeUinKey)
        publishState()
        Theme.isQQActive = isLoggedIn
        Task { @MainActor in
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
    }

    func removeSavedAccount(_ targetUin: String) throws {
        guard targetUin != activeUin else { throw AuthError.cannotRemoveActive }
        let next = records.filter { $0.uin != targetUin }
        guard Self.saveRecordsToKeychain(next) else { throw AuthError.saveFailed }
        records = next
        publishState()
        Theme.isQQActive = isLoggedIn
        Task { @MainActor in
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
    }

    /// Deactivates the active QQ Music session when switching to a NetEase account,
    /// while preserving all saved QQ Music accounts in the 3-slot list.
    func deactivateForSwitch() {
        guard !activeUin.isEmpty else { return }
        activeUin = ""
        defaults.set("", forKey: Self.activeUinKey)
        PlayerService.shared.suspendForAccountChange()
        publishState()
        Theme.isQQActive = isLoggedIn
        Task { @MainActor in
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
    }

    func logout() {
        let current = activeUin
        let next = records.filter { $0.uin != current }
        _ = Self.saveRecordsToKeychain(next)
        records = next
        activeUin = ""
        defaults.set("", forKey: Self.activeUinKey)
        PlayerService.shared.suspendForAccountChange()
        publishState()

        let store = WKWebsiteDataStore.default().httpCookieStore
        store.getAllCookies { existing in
            for cookie in existing {
                let domain = cookie.domain.lowercased()
                if Self.cookieDomains.contains(where: { domain == $0 || domain.hasSuffix(".\($0)") }) {
                    store.delete(cookie)
                }
            }
        }
    }

    private func completeLogin(rawCookies: [String: String], fromWeb: Bool) async throws {
        var filtered: [String: String] = [:]
        for (rawK, rawV) in rawCookies {
            let k = rawK.trimmingCharacters(in: .whitespacesAndNewlines)
            let v = rawV.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty, !v.isEmpty else { continue }
            if Self.retainedKeys.contains(k) || !fromWeb {
                filtered[k] = v
            }
        }

        guard !Self.extractIdentity(from: filtered).isEmpty else {
            throw AuthError.missingIdentity(fromWeb: fromWeb)
        }
        guard Self.hasCredential(in: filtered) else {
            throw AuthError.missingCredential(fromWeb: fromWeb)
        }

        let resolvedUin = Self.extractUin(from: filtered)
        let header = Self.buildCookieHeader(filtered)
        async let profileTask = Self.fetchProfile(uin: resolvedUin, cookieHeader: header, cookies: filtered)
        async let vipTask = Self.fetchVipBadge(uin: resolvedUin, cookieHeader: header, cookies: filtered)
        let (profile, badge) = await (profileTask, vipTask)

        let record = SavedRecord(
            uin: resolvedUin,
            nickname: profile.nickname,
            vipBadge: !profile.vipBadge.isEmpty ? profile.vipBadge : badge,
            avatarURL: profile.avatarURL,
            cookies: filtered
        )

        var next = records
        if let idx = next.firstIndex(where: { $0.uin == resolvedUin }) {
            next[idx] = record
        } else {
            let otherCount = AccountStore.shared.savedAccounts.count + ExtraPlatformAuthStore.shared.savedAccounts.count
            guard next.count + otherCount < AccountSlotPolicy.maxAccounts else {
                throw AuthError.accountLimitReached
            }
            next.append(record)
        }

        guard Self.saveRecordsToKeychain(next) else {
            throw AuthError.saveFailed
        }
        AccountStore.shared.deactivateForSwitch()
        ExtraPlatformAuthStore.shared.deactivateForSwitch()
        records = next
        activeUin = resolvedUin
        defaults.set(activeUin, forKey: Self.activeUinKey)
        publishState()
        Theme.isQQActive = isLoggedIn
        if isLoggedIn { HomeFeedBlock.enablePlatformForNewAccount(.qq) }
        Task { @MainActor in
            let scope = AccountStore.shared.offlineScope
            DownloadManager.shared.activate(accountScope: scope)
            #if os(iOS)
            SettingsManager.shared.syncSectionSettings(forAccountKey: scope)
            #endif
        }
    }

    private func publishState() {
        savedAccounts = records.map {
            SavedAccountSummary(id: $0.uin, nickname: $0.nickname, vipBadge: $0.vipBadge, avatarURL: $0.avatarURL)
        }
        // 凭证被清掉的账号就是「已经被自动退出」的那批：标记后列表上提示重新登录。
        for record in records where !Self.hasCredential(in: record.cookies) {
            AccountSessionHealth.markExpired(platform: .qq, id: record.uin)
        }
        if let active = records.first(where: { $0.uin == activeUin }),
           !Self.extractIdentity(from: active.cookies).isEmpty,
           Self.hasCredential(in: active.cookies) {
            AccountSessionHealth.clearExpired(platform: .qq, id: active.uin)
            let switchedAccount = uin != active.uin
            isLoggedIn = true
            uin = active.uin
            nickname = active.nickname
            vipBadge = active.vipBadge
            avatarURL = active.avatarURL
            if switchedAccount || (likedPlaylist == nil && createdPlaylists.isEmpty && collectedPlaylists.isEmpty) {
                restoreCachedLibrary(for: active.uin)
            }
        } else {
            isLoggedIn = false
            uin = ""
            nickname = ""
            vipBadge = ""
            avatarURL = ""
            likedPlaylist = nil
            likedTrackIDs = []
            createdPlaylists = []
            collectedPlaylists = []
        }
    }

    func refreshLibrary() async {
        guard !libraryOffline, isLoggedIn, var active = records.first(where: { $0.uin == activeUin }) else { return }
        let currentUin = active.uin
        guard !currentUin.isEmpty, currentUin.allSatisfy(\.isNumber) else { return }

        let needsProfileHeal = Self.usableNickname(active.nickname).isEmpty
            || active.avatarURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || active.vipBadge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if needsProfileHeal {
            let header = Self.buildCookieHeader(active.cookies)
            async let pTask = Self.fetchProfile(uin: currentUin, cookieHeader: header, cookies: active.cookies, usesFallback: false)
            async let vTask = Self.fetchVipBadge(uin: currentUin, cookieHeader: header, cookies: active.cookies)
            let (healedProfile, healedVip) = await (pTask, vTask)
            if activeUin == currentUin, let idx = records.firstIndex(where: { $0.uin == currentUin }) {
                var changed = false
                if !healedProfile.nickname.isEmpty && records[idx].nickname != healedProfile.nickname {
                    records[idx].nickname = healedProfile.nickname
                    changed = true
                }
                if !healedProfile.avatarURL.isEmpty && records[idx].avatarURL != healedProfile.avatarURL {
                    records[idx].avatarURL = healedProfile.avatarURL
                    changed = true
                }
                let finalVip = !healedProfile.vipBadge.isEmpty ? healedProfile.vipBadge : healedVip
                if !finalVip.isEmpty && records[idx].vipBadge != finalVip {
                    records[idx].vipBadge = finalVip
                    changed = true
                }
                if changed {
                    _ = Self.saveRecordsToKeychain(records)
                    publishState()
                    if let updated = records.first(where: { $0.uin == currentUin }) {
                        active = updated
                    }
                }
            }
        }

        let header = Self.buildCookieHeader(active.cookies)
        let playlistCookie = Self.playlistCookieHeader(active.cookies)
        let cookieCandidates = [playlistCookie, header]
            .filter { !$0.isEmpty }
            .reduce(into: [String]()) { out, val in
                if !out.contains(val) { out.append(val) }
            }
        let gtk = Self.calcGtk(active.cookies)

        var liked: PlaylistSummary?
        var created: [PlaylistSummary] = []
        var collected: [PlaylistSummary] = []
        var createdIDs = Set<String>()
        var collectedIDs = Set<String>()

        func appendDissItem(_ item: [String: Any], owned: Bool) {
            let dirid = Self.intValue(item["dirid"] ?? item["dirId"])
            let dissidStr = Self.nonZeroID(item["dissid"] ?? item["diss_id"] ?? item["dissId"])
            let tidStr = Self.nonZeroID(item["tid"])
            let fallbackIdStr = Self.nonZeroID(item["id"])
            let rawName = Self.firstNonEmpty(
                item["dirName"], item["diss_name"], item["dissname"],
                item["name"], item["title"], item["dissName"]
            )
            let hostname = Self.stringValue(item["hostname"])
            let checkText = "\(rawName) \(hostname)"
            if checkText.lowercased().contains("qzone") || checkText.contains("空间") || checkText.contains("背景音乐") {
                return
            }

            if dirid == 201 || (dirid == 0 && ["我喜欢", "我的喜欢", "喜欢的音乐"].contains(rawName)) {
                let resolvedId = !dissidStr.isEmpty ? dissidStr : (!tidStr.isEmpty ? tidStr : (!fallbackIdStr.isEmpty ? fallbackIdStr : "201"))
                let count = Self.intValue(item["songNum"] ?? item["song_cnt"] ?? item["songnum"] ?? item["total_song_num"] ?? item["num0"] ?? item["song_count"])
                if liked == nil || ((liked?.id == "201" || liked?.trackCount == 0) && (!resolvedId.isEmpty && resolvedId != "201" || count > 0)) {
                    liked = PlaylistSummary(
                        id: resolvedId,
                        name: rawName.isEmpty ? "我喜欢的音乐" : rawName,
                        coverURL: resolvePlaylistCoverURL(playlistID: resolvedId, remoteURL: "", isLiked: true),
                        trackCount: count,
                        dirid: 201
                    )
                }
                return
            }

            if dissidStr.isEmpty && tidStr.isEmpty && dirid > 0 { return }
            let id = !dissidStr.isEmpty ? dissidStr : (!tidStr.isEmpty ? tidStr : fallbackIdStr)
            guard !id.isEmpty, id != "0" else { return }
            let remoteCover = ["diss_cover", "dir_pic_url", "logo", "albumPicUrl", "bigpicUrl", "picUrl", "picurl", "pic_url", "cover", "cover_url", "headurl", "imgurl"]
                .lazy.compactMap { Self.httpsURL(Self.stringValue(item[$0])) }
                .first { !$0.isEmpty } ?? ""
            var count = Self.intValue(item["songNum"] ?? item["song_cnt"] ?? item["songnum"] ?? item["total_song_num"] ?? item["song_count"])
            if count == 0, let sub = item["subtitle"] as? String,
               let range = sub.range(of: #"\d+"#, options: .regularExpression),
               let parsed = Int(sub[range]) {
                count = parsed
            }
            let name = rawName.isEmpty ? "未命名歌单" : rawName

            if owned {
                if !createdIDs.insert(id).inserted {
                    if let idx = created.firstIndex(where: { $0.id == id }) {
                        if dirid > 0 && created[idx].dirid == 0 { created[idx].dirid = dirid }
                        if created[idx].trackCount == 0 && count > 0 { created[idx].trackCount = count }
                    }
                    return
                }
                created.append(PlaylistSummary(
                    id: id,
                    name: name,
                    coverURL: resolvePlaylistCoverURL(playlistID: id, remoteURL: remoteCover),
                    trackCount: count,
                    dirid: dirid
                ))
            } else {
                guard collectedIDs.insert(id).inserted else { return }
                collected.append(PlaylistSummary(
                    id: id,
                    name: name,
                    coverURL: resolvePlaylistCoverURL(playlistID: id, remoteURL: remoteCover),
                    trackCount: count,
                    dirid: dirid
                ))
            }
        }

        var receivedCreated = false
        var receivedCollected = false
        // 1. Modern App channel (required for WeChat 64-bit wxuin / str_musicid accounts)
        if let baseData = await Self.postAppMusicu(
            module: "music.musicasset.PlaylistBaseRead",
            method: "GetPlaylistByUin",
            param: ["uin": currentUin],
            uin: currentUin,
            cookies: active.cookies
        ), let rows = baseData["v_playlist"] as? [[String: Any]] {
            receivedCreated = !rows.isEmpty
            for row in rows {
                appendDissItem(row, owned: true)
            }
        }

        var euin = Self.encryptedUin(from: active.cookies)
        if euin.isEmpty {
            let discoverURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&ct=20&userid=0&reqfrom=1&reqtype=0&format=json"
            for ck in cookieCandidates {
                if let res = await Self.httpGetJSON(discoverURL, cookieHeader: ck, referer: "https://y.qq.com/portal/profile.html"),
                   let data = res["data"] as? [String: Any],
                   let creator = data["creator"] as? [String: Any] {
                    let discovered = Self.stringValue(creator["encrypt_uin"] ?? creator["encryptUin"])
                    if !discovered.isEmpty {
                        euin = discovered
                        if let idx = records.firstIndex(where: { $0.uin == currentUin }) {
                            records[idx].cookies["encryptUin"] = discovered
                            records[idx].cookies["euin"] = discovered
                            _ = Self.saveRecordsToKeychain(records)
                            if let updated = records.first(where: { $0.uin == currentUin }) {
                                active = updated
                            }
                        }
                        break
                    }
                }
            }
        }
        if !euin.isEmpty {
            var offset = 0
            for _ in 0..<20 {
                guard let favData = await Self.postAppMusicu(
                    module: "music.musicasset.PlaylistFavRead",
                    method: "CgiGetPlaylistFavInfo",
                    param: ["uin": euin, "offset": offset, "size": 100],
                    uin: currentUin,
                    cookies: active.cookies
                ), let rows = favData["v_list"] as? [[String: Any]] else {
                    break
                }
                receivedCollected = true
                let prevCount = collected.count
                for row in rows {
                    appendDissItem(row, owned: false)
                }
                offset += rows.count
                if rows.isEmpty || Self.intValue(favData["hasmore"]) != 1 || collected.count == prevCount {
                    break
                }
            }
        }

        // 2. Legacy c.y.qq.com channel fallback (trying playlistCookieHeader without uin=wxuin first)
        if liked == nil || created.isEmpty {
            let homeURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid=\(currentUin)&reqfrom=1&g_tk=\(gtk)&loginUin=\(currentUin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            for ck in cookieCandidates {
                if let home = await Self.httpGetJSON(homeURL, cookieHeader: ck, referer: "https://y.qq.com/portal/profile.html"),
                   Self.intValue(home["code"]) == 0,
                   let data = home["data"] as? [String: Any] {
                    if let creator = data["creator"] as? [String: Any] {
                        let nick = Self.usableNickname(creator["nick"] as? String)
                        let head = Self.httpsURL(creator["headpic"] as? String ?? "")
                        var vip = Self.parseVipBadge(from: creator)
                        if vip.isEmpty { vip = await Self.fetchVipBadge(uin: currentUin, cookieHeader: header, cookies: active.cookies) }
                        if let idx = records.firstIndex(where: { $0.uin == currentUin }) {
                            if !nick.isEmpty { records[idx].nickname = nick }
                            if !head.isEmpty { records[idx].avatarURL = head }
                            if !vip.isEmpty { records[idx].vipBadge = vip }
                            _ = Self.saveRecordsToKeychain(records)
                            publishState()
                        }
                    }
                    if let mymusic = data["mymusic"] as? [[String: Any]], let fav = mymusic.first {
                        let id = Self.stringValue(fav["id"])
                        if !id.isEmpty, id != "0", liked == nil || liked?.id == "201" {
                            liked = PlaylistSummary(
                                id: id,
                                name: "我喜欢的音乐",
                                coverURL: resolvePlaylistCoverURL(playlistID: id, remoteURL: "", isLiked: true),
                                trackCount: Self.intValue(fav["num0"]),
                                dirid: 201
                            )
                        }
                    }
                    if let mydiss = data["mydiss"] as? [String: Any], let list = mydiss["list"] as? [[String: Any]] {
                        for item in list {
                            appendDissItem(item, owned: true)
                        }
                    }
                    if liked != nil || !created.isEmpty { break }
                }
            }
        }

        if liked == nil || created.isEmpty {
            let createdURL = "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin=\(currentUin)&sin=0&size=200&g_tk=\(gtk)&loginUin=\(currentUin)&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            for ck in cookieCandidates {
                if let res = await Self.httpGetJSON(createdURL, cookieHeader: ck, referer: "https://y.qq.com/portal/profile.html"),
                   let data = res["data"] as? [String: Any],
                   let list = data["disslist"] as? [[String: Any]], !list.isEmpty {
                    for item in list {
                        appendDissItem(item, owned: true)
                    }
                    break
                }
            }
        }

        if collected.isEmpty {
            let favURL = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=\(currentUin)&reqtype=3&sin=0&ein=80&g_tk=\(gtk)&loginUin=\(currentUin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            for ck in cookieCandidates {
                if let res = await Self.httpGetJSON(favURL, cookieHeader: ck, referer: "https://y.qq.com/portal/profile.html"),
                   let data = res["data"] as? [String: Any],
                   let list = data["cdlist"] as? [[String: Any]], !list.isEmpty {
                    for item in list {
                        appendDissItem(item, owned: false)
                    }
                    break
                }
            }
        }

        // 3. Official PlayListDataServer.GetUserPlaylist fallback (order: 1=created, 2=collected, 3=liked)
        let lt = Self.loginType(from: active.cookies)
        let lk = Self.loginKey(from: active.cookies)
        let numericUin = Int64(currentUin) ?? 0
        for (order, missing) in [(1, created.isEmpty), (2, collected.isEmpty), (3, liked == nil)] where missing {
            var comm: [String: Any] = [
                "ct": 24,
                "cv": 0,
                "uin": numericUin,
                "qq": currentUin,
                "g_tk": gtk,
                "platform": "yqq",
                "tmeLoginType": lt,
                "format": "json",
            ]
            if !lk.isEmpty { comm["authst"] = lk }
            let payload: [String: Any] = [
                "comm": comm,
                "req_1": [
                    "module": "music.musichallSong.PlayListDataServer",
                    "method": "GetUserPlaylist",
                    "param": [
                        "uin": numericUin,
                        "sin": 0,
                        "size": 200,
                        "order": order,
                    ],
                ],
            ]
            for ck in cookieCandidates {
                if let res = await postMusicu(payload, cookieOverride: ck),
                   let list = Self.extractPlaylistArray(from: res), !list.isEmpty {
                    for item in list {
                        appendDissItem(item, owned: order != 2)
                    }
                    break
                }
            }
        }

        guard activeUin == currentUin, !Task.isCancelled, !libraryOffline,
              liked != nil || !created.isEmpty || !collected.isEmpty else { return }
        if let liked { likedPlaylist = liked }
        if receivedCreated || !created.isEmpty { createdPlaylists = created }
        if receivedCollected || !collected.isEmpty { collectedPlaylists = collected }
        storeCachedLibrary(for: currentUin)
        if let likedId = liked?.id, !likedId.isEmpty, likedId != "201" {
            if let detail = try? await fetchPlaylistDetail(dissid: likedId), activeUin == currentUin {
                likedTrackIDs = Set(detail.tracks.map(\.id))
                storeCachedLibrary(for: currentUin)
            }
        }
        guard activeUin == currentUin, !Task.isCancelled else { return }
        playlistSync?.cancel()
        let pending = createdPlaylists
        playlistSync = Task(priority: .utility) { [weak self] in
            for playlist in pending {
                guard let self, !Task.isCancelled, self.activeUin == currentUin else { return }
                let network = DownloadManager.shared.network
                guard network.connected, !network.expensive, !network.constrained else { return }
                if let saved = self.cachedPlaylistDetail(id: playlist.id),
                   saved.tracks.count == playlist.trackCount { continue }
                _ = try? await self.fetchPlaylistDetail(dissid: playlist.id)
            }
        }
    }

    private static func calcGtk(_ cookies: [String: String]) -> Int {
        let key = ["p_skey", "skey", "qm_keyst", "qqmusic_key"]
            .compactMap { cookies[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        var hash: Int32 = 5381
        for unit in key.utf16 {
            hash = hash &+ (hash &<< 5) &+ Int32(unit)
        }
        return Int(hash & 0x7fffffff)
    }

    private static func httpsURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("//") { return "https:" + s }
        if s.hasPrefix("http://") { return "https://" + s.dropFirst(7) }
        return s
    }

    private static func stringValue(_ raw: Any?) -> String {
        if let s = raw as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = raw as? NSNumber { return n.stringValue }
        return ""
    }

    private static func httpGetJSON(_ urlString: String, cookieHeader: String, referer: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue(apiUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private struct CachedTrackEntry: Codable {
        let track: Track
        let mid: String
        let mediaMid: String
    }

    private struct CachedPlaylistSnapshot: Codable {
        let entries: [CachedTrackEntry]
        let playCount: Int
        let description: String
    }

    private struct CachedLibrarySnapshot: Codable {
        let likedPlaylist: PlaylistSummary?
        let createdPlaylists: [PlaylistSummary]
        let collectedPlaylists: [PlaylistSummary]
        let likedTrackIDs: [Int]
    }

    private struct CachedHomeSnapshot: Codable {
        let playlists: [PlaylistSummary]
        let charts: [PlaylistSummary]
        let newSongs: [CachedTrackEntry]
        let newAlbums: [AlbumSummary]
        let topArtists: [ArtistSummary]
    }

    private var playlistDetailMemoryCache: [String: PlaylistDetail] = [:]

    private static var playlistCacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AntunesQQPlaylistCache", isDirectory: true)
    }

    private static var libraryDirectory: URL {
        KumonePaths.applicationSupport.appendingPathComponent("QQPlaylists", isDirectory: true)
    }

    private var accountPlaylistDirectory: URL {
        Self.libraryDirectory.appendingPathComponent(OfflineMetadataStore.key(activeUin), isDirectory: true)
    }

    private static var trackRegistryFileURL: URL {
        playlistCacheDir.appendingPathComponent("track-registry.json")
    }

    private func restoreTrackRegistry() {
        guard let data = try? Data(contentsOf: Self.trackRegistryFileURL),
              let decoded = try? JSONDecoder().decode([Int: TrackMeta].self, from: data)
        else { return }
        trackRegistry = decoded
    }

    private func persistTrackRegistry() {
        let trimmed = trackRegistry.count > 1500 ? Dictionary(uniqueKeysWithValues: Array(trackRegistry.prefix(1500))) : trackRegistry
        let dir = Self.playlistCacheDir
        if let data = try? JSONEncoder().encode(trimmed) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: Self.trackRegistryFileURL, options: .atomic)
        }
    }

    private func restoreCachedLibrary(for targetUin: String) {
        let name = "library-\(targetUin).json"
        let file = Self.libraryDirectory.appendingPathComponent(name)
        let legacy = Self.playlistCacheDir.appendingPathComponent(name)
        guard let data = (try? Data(contentsOf: file)) ?? (try? Data(contentsOf: legacy)),
              let snap = try? JSONDecoder().decode(CachedLibrarySnapshot.self, from: data)
        else {
            likedPlaylist = nil
            createdPlaylists = []
            collectedPlaylists = []
            likedTrackIDs = []
            return
        }
        if let liked = snap.likedPlaylist {
            likedPlaylist = PlaylistSummary(
                id: liked.id,
                name: liked.name,
                coverURL: resolvePlaylistCoverURL(playlistID: liked.id, remoteURL: "", isLiked: true),
                trackCount: liked.trackCount,
                isToplist: liked.isToplist,
                dirid: liked.dirid > 0 ? liked.dirid : 201
            )
        } else {
            likedPlaylist = nil
        }
        createdPlaylists = snap.createdPlaylists.map { p in
            PlaylistSummary(
                id: p.id,
                name: p.name,
                coverURL: resolvePlaylistCoverURL(playlistID: p.id, remoteURL: p.coverURL),
                trackCount: p.trackCount,
                isToplist: p.isToplist,
                dirid: p.dirid
            )
        }
        collectedPlaylists = snap.collectedPlaylists
        likedTrackIDs = Set(snap.likedTrackIDs)
    }

    private func storeCachedLibrary(for targetUin: String) {
        guard !targetUin.isEmpty else { return }
        let snap = CachedLibrarySnapshot(
            likedPlaylist: likedPlaylist,
            createdPlaylists: createdPlaylists,
            collectedPlaylists: collectedPlaylists,
            likedTrackIDs: Array(likedTrackIDs)
        )
        let dir = Self.libraryDirectory
        if let data = try? JSONEncoder().encode(snap) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("library-\(targetUin).json"), options: .atomic)
        }
    }

    var homeAccountUin: String {
        if isLoggedIn, !activeUin.isEmpty { return activeUin }
        return savedPlaybackAccounts().first?.id ?? "0"
    }

    func cachedHomeData() -> (playlists: [PlaylistSummary], charts: [PlaylistSummary], newSongs: [Track], newAlbums: [AlbumSummary], topArtists: [ArtistSummary])? {
        let scope = homeAccountUin
        let file = Self.playlistCacheDir.appendingPathComponent("recommend-home-\(scope).json")
        guard let data = try? Data(contentsOf: file),
              let snap = try? JSONDecoder().decode(CachedHomeSnapshot.self, from: data)
        else { return nil }
        for entry in snap.newSongs {
            registerTrack(id: entry.track.id, mid: entry.mid, mediaMid: entry.mediaMid)
        }
        return (snap.playlists, snap.charts, snap.newSongs.map(\.track), snap.newAlbums, snap.topArtists)
    }

    private func storeCachedHomeData(playlists: [PlaylistSummary], charts: [PlaylistSummary], newSongs: [Track], newAlbums: [AlbumSummary], topArtists: [ArtistSummary], scope: String) {
        guard !playlists.isEmpty || !charts.isEmpty || !newSongs.isEmpty else { return }
        let entries: [CachedTrackEntry] = newSongs.map { t in
            let meta = trackRegistry[t.id]
            return CachedTrackEntry(track: t, mid: meta?.mid ?? "", mediaMid: meta?.mediaMid ?? "")
        }
        let snap = CachedHomeSnapshot(playlists: playlists, charts: charts, newSongs: entries, newAlbums: newAlbums, topArtists: topArtists)
        let dir = Self.playlistCacheDir
        if let data = try? JSONEncoder().encode(snap) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("recommend-home-\(scope).json"), options: .atomic)
        }
    }

    func cachedExplore(category: String) -> [PlaylistSummary]? {
        let safe = category.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "default"
        let file = Self.playlistCacheDir.appendingPathComponent("explore-\(homeAccountUin)-\(safe).json")
        guard let data = try? Data(contentsOf: file),
              let list = try? JSONDecoder().decode([PlaylistSummary].self, from: data),
              !list.isEmpty
        else { return nil }
        return list
    }

    private func storeCachedExplore(category: String, playlists: [PlaylistSummary]) {
        guard !playlists.isEmpty else { return }
        let safe = category.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "default"
        let dir = Self.playlistCacheDir
        if let data = try? JSONEncoder().encode(playlists) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("explore-\(homeAccountUin)-\(safe).json"), options: .atomic)
        }
    }

    func cachedPlaylistDetail(id: String) -> PlaylistDetail? {
        if let hit = playlistDetailMemoryCache[id] {
            return hit
        }
        let file = accountPlaylistDirectory.appendingPathComponent("\(id).json")
        let legacy = Self.playlistCacheDir.appendingPathComponent("\(id).json")
        let known = id != "201" && (likedPlaylist?.id == id || createdPlaylists.contains { $0.id == id }
            || collectedPlaylists.contains { $0.id == id } || id.hasPrefix("top-"))
        guard let data = (try? Data(contentsOf: file)) ?? (known ? try? Data(contentsOf: legacy) : nil),
              let snap = try? JSONDecoder().decode(CachedPlaylistSnapshot.self, from: data)
        else { return nil }
        for entry in snap.entries {
            registerTrack(id: entry.track.id, mid: entry.mid, mediaMid: entry.mediaMid)
        }
        let detail = PlaylistDetail(
            tracks: snap.entries.map(\.track),
            playCount: snap.playCount,
            description: snap.description
        )
        playlistDetailMemoryCache[id] = detail
        return detail
    }

    private func storePlaylistDetailCache(id: String, detail: PlaylistDetail) {
        playlistDetailMemoryCache[id] = detail
        let entries: [CachedTrackEntry] = detail.tracks.map { t in
            let meta = trackRegistry[t.id]
            return CachedTrackEntry(track: t, mid: meta?.mid ?? "", mediaMid: meta?.mediaMid ?? "")
        }
        let snap = CachedPlaylistSnapshot(entries: entries, playCount: detail.playCount, description: detail.description)
        let dir = accountPlaylistDirectory
        if let data = try? JSONEncoder().encode(snap) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("\(id).json"), options: .atomic)
        }
        persistTrackRegistry()
    }

    func fetchPlaylistDetail(dissid: String, publicRead: Bool = false) async throws -> PlaylistDetail {
        guard publicRead || isLoggedIn else { throw AuthError.accountNotFound }
        let currentUin = publicRead ? homeAccountUin : activeUin
        let activeCookies = records.first(where: { $0.uin == currentUin })?.cookies ?? [:]
        let playlistCookie = Self.playlistCookieHeader(activeCookies)
        let header = playlistCookie.isEmpty ? (publicRead ? effectiveCookieHeader : cookieHeader) : playlistCookie
        let bust = Int(Date().timeIntervalSince1970 * 1000)
        let urlString = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(dissid)&loginUin=\(currentUin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&_=\(bust)"
        if let root = await Self.httpGetJSON(urlString, cookieHeader: header, referer: "https://y.qq.com/n/yqq/playlist"),
           let cdlist = root["cdlist"] as? [[String: Any]],
           let cd = cdlist.first {
            let playCount = (cd["visitnum"] as? Int) ?? (cd["listennum"] as? Int) ?? (cd["listen_num"] as? Int) ?? 0
            let desc = (cd["desc"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let songs = cd["songlist"] as? [[String: Any]] ?? []
            let result = songs.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
            if !result.isEmpty {
                let detail = PlaylistDetail(tracks: result, playCount: playCount, description: desc)
                guard publicRead || currentUin == activeUin else { throw CancellationError() }
                if !publicRead { storePlaylistDetailCache(id: dissid, detail: detail) }
                return detail
            }
        }
        let fallback = await fetchPlaylistDetailViaMusicu(dissid: dissid, uin: currentUin,
                                                         cookies: activeCookies, header: header)
        guard publicRead || currentUin == activeUin else { throw CancellationError() }
        if !publicRead, fallback.tracks.isEmpty {
            let summary = likedPlaylist?.id == dissid ? likedPlaylist : createdPlaylists.first { $0.id == dissid }
            if summary?.trackCount != 0, let cached = cachedPlaylistDetail(id: dissid),
               !cached.tracks.isEmpty { return cached }
        }
        if !publicRead, !fallback.tracks.isEmpty { storePlaylistDetailCache(id: dissid, detail: fallback) }
        return fallback
    }

    private func fetchPlaylistDetailViaMusicu(dissid: String, uin: String, cookies: [String: String],
                                             header: String) async -> PlaylistDetail {
        guard let tid = Int64(dissid.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return PlaylistDetail(tracks: [], playCount: 0, description: "")
        }
        let param: [String: Any] = ["disstid": tid, "userinfo": 1, "tag": 1, "song_begin": 0, "song_num": 500]
        let data: [String: Any]?
        if let appData = await Self.postAppMusicu(
            module: "music.srfDissInfo.aiDissInfo",
            method: "uniform_get_Dissinfo",
            param: param,
            uin: uin.isEmpty ? "0" : uin,
            cookies: cookies
        ) {
            data = appData
        } else if let res = await postMusicu([
            "comm": ["ct": 24, "cv": 0],
            "req_0": [
                "module": "music.srfDissInfo.aiDissInfo",
                "method": "uniform_get_Dissinfo",
                "param": param,
            ],
        ], cookieOverride: header), let req0 = res["req_0"] as? [String: Any] {
            data = req0["data"] as? [String: Any]
        } else {
            data = nil
        }
        guard let data else { return PlaylistDetail(tracks: [], playCount: 0, description: "") }
        let dirinfo = data["dirinfo"] as? [String: Any]
        let playCount = dirinfo?["listennum"] as? Int ?? 0
        let desc = Self.unescapeHTML(dirinfo?["desc"] as? String ?? "")
        let songs = data["songlist"] as? [[String: Any]] ?? []
        let tracks = songs.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
        return PlaylistDetail(tracks: tracks, playCount: playCount, description: desc)
    }

    func fetchPlaylistTracks(dissid: String) async throws -> [Track] {
        try await fetchPlaylistDetail(dissid: dissid).tracks
    }

    struct ResolvedAudio: Sendable {
        let url: URL
        let fileType: String
        let level: String
    }

    nonisolated static func mediaIdentifier(_ song: [String: Any], fallback: String) -> String {
        let file = song["file"] as? [String: Any]
        let values: [Any?] = [file?["media_mid"], file?["mediaMid"], song["strMediaMid"], song["media_mid"], song["mediaMid"]]
        for value in values {
            guard let text = value as? String else { continue }
            let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && id != fallback { return id }
        }
        return fallback
    }

    nonisolated static func sqCandidate(_ url: URL?) -> URL? {
        guard let url, !["mp3", "m4a", "aac"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    private func refreshedMediaID(track: Track, songMID: String) async -> String? {
        let query = [track.name, track.artists.first?.name ?? ""].joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, let rows = await searchSongRows(query: query, limit: 15) else { return nil }
        for row in rows {
            let mid = (row["mid"] ?? row["songmid"]) as? String
            guard mid == songMID else { continue }
            return Self.mediaIdentifier(row, fallback: songMID)
        }
        return nil
    }

    func resolveAudio(songmid: String, mediaMid: String, preferredQuality: String, downloadTrack: Track? = nil) async -> ResolvedAudio? {
        let smid = songmid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !smid.isEmpty else { return nil }
        let mmid = mediaMid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? smid : mediaMid.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRec = isLoggedIn ? records.first(where: { $0.uin == activeUin }) : records.first(where: { !$0.cookies.isEmpty })
        let currentUin = activeRec?.uin ?? (isLoggedIn && !activeUin.isEmpty ? activeUin : "0")
        let activeCookies = activeRec?.cookies
        let header = effectiveCookieHeader
        let g = guid()

        let tiers: [(prefix: String, ext: String, level: String)]
        switch preferredQuality {
        case "standard":
            tiers = [("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        case "exhigh", "higher":
            tiers = [("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        case "lossless":
            tiers = [("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        case "hires":
            tiers = [("RS01", "flac", "hires"), ("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        case "sky", "jyeffect":
            let spatialLevel = preferredQuality == "jyeffect" ? "jyeffect" : "sky"
            tiers = [("Q000", "flac", spatialLevel), ("RS01", "flac", "hires"), ("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        case "jymaster":
            tiers = [("AI00", "flac", "jymaster"), ("Q000", "flac", "sky"), ("RS01", "flac", "hires"), ("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        default:
            tiers = [("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard")]
        }

        var currentMediaID = mmid
        var refreshed = false
        for tier in tiers {
            let premium = ["AI00", "Q000", "RS01"].contains(tier.prefix)
            let losslessDownload = downloadTrack != nil && tier.ext == "flac"
            func candidate(_ mediaID: String) async -> URL? {
                let filename = "\(tier.prefix)\(mediaID).\(tier.ext)"
                guard let url = await Self.requestVkeyURL(songmid: smid, filename: filename, uin: currentUin,
                                                         guid: g, cookieHeader: header, cookies: activeCookies) else { return nil }
                if losslessDownload && Self.sqCandidate(url) == nil { return nil }
                if premium, !(await Self.isReachableAudioURL(url)) { return nil }
                return url
            }
            var url = await candidate(currentMediaID)
            if url == nil, losslessDownload, let downloadTrack, !refreshed, !Task.isCancelled {
                refreshed = true
                currentMediaID = await refreshedMediaID(track: downloadTrack, songMID: smid) ?? mmid
                url = await candidate(currentMediaID)
            }
            guard !Task.isCancelled else { return nil }
            if let url {
                if let downloadTrack, currentMediaID != mmid, trackRegistry[downloadTrack.id]?.mid == smid {
                    registerTrack(id: downloadTrack.id, mid: smid, mediaMid: currentMediaID)
                }
                return ResolvedAudio(url: url, fileType: tier.ext, level: tier.level)
            }
        }
        if let fallback = await Self.requestVkeyURL(songmid: smid, filename: nil, uin: currentUin, guid: g, cookieHeader: header, cookies: activeCookies) {
            let lower = fallback.absoluteString.lowercased()
            let ext = lower.contains(".flac") ? "flac" : lower.contains(".mp3") ? "mp3" : "m4a"
            return ResolvedAudio(url: fallback, fileType: ext, level: "standard")
        }
        return nil
    }

    func resolveAudioURL(songmid: String, mediaMid: String, preferredQuality: String) async -> URL? {
        await resolveAudio(songmid: songmid, mediaMid: mediaMid, preferredQuality: preferredQuality)?.url
    }

    func downloadResource(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        guard let meta = trackMeta(for: track.id),
              let resolved = await resolveAudio(songmid: meta.mid, mediaMid: meta.mediaMid, preferredQuality: level, downloadTrack: track) else {
            throw OfflineAudioError.unavailable
        }
        guard !resolved.url.path.lowercased().contains("trial") else { throw OfflineAudioError.previewOnly }
        let ext = resolved.fileType.lowercased()
        let format = OfflineAudioFormat(rawValue: ext) ?? (ext == "flac" ? .flac : (ext == "m4a" || ext == "aac" ? .m4a : .mp3))
        var byteCount: Int64 = 1
        var headReq = URLRequest(url: resolved.url, timeoutInterval: 8)
        headReq.httpMethod = "HEAD"
        headReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        headReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let (_, resp) = try? await URLSession.shared.data(for: headReq),
           let http = resp as? HTTPURLResponse,
           http.statusCode == 200, http.expectedContentLength > 0 {
            byteCount = http.expectedContentLength
        }
        let md5 = Data("qq:\(track.id):\(meta.mid):\(level)".utf8).md5Hex().lowercased()
        let duration = track.duration > 0 ? track.duration : 1
        let identity = OfflineAudioIdentity(
            accountScope: accountScope,
            trackID: track.id,
            source: Upstream.tag,
            quality: resolved.level.isEmpty ? level : resolved.level,
            format: format,
            contentMD5: md5
        )
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: byteCount, duration: duration)
        return OfflineAudioResource(descriptor: descriptor, url: resolved.url, headers: ["Referer": "https://y.qq.com/"])
    }

    private static func isReachableAudioURL(_ url: URL) async -> Bool {
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "HEAD"
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        if let (_, response) = try? await URLSession.shared.data(for: req),
           let http = response as? HTTPURLResponse {
            if http.statusCode == 200 || http.statusCode == 206 { return true }
            if http.statusCode == 404 || http.statusCode == 410 { return false }
        }
        guard !Task.isCancelled else { return false }
        req.httpMethod = "GET"
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (bytes, response) = try? await URLSession.shared.bytes(for: req),
              let http = response as? HTTPURLResponse else { return false }
        defer { bytes.task.cancel() }
        return http.statusCode == 206 || http.statusCode == 200
    }

    private static func requestVkeyURL(songmid: String, filename: String?, uin: String, guid: String, cookieHeader: String, cookies: [String: String]? = nil) async -> URL? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return nil }
        var param: [String: Any] = [
            "guid": guid,
            "songmid": [songmid],
            "songtype": [0],
            "uin": uin,
            "loginflag": 1,
            "platform": "20",
        ]
        if let filename, !filename.isEmpty {
            param["filename"] = [filename]
        }
        var comm: [String: Any] = ["uin": uin, "format": "json", "ct": 20, "cv": 0]
        var requestCookie = cookieHeader
        if let cookies {
            let key = loginKey(from: cookies)
            let lt = loginType(from: cookies)
            if !key.isEmpty { comm["authst"] = key }
            if !uin.isEmpty && uin != "0" {
                comm["qq"] = uin
                comm["tmeLoginType"] = lt
            }
            if lt == 1 {
                let appCookie = appCookieHeader(uin: uin, cookies: cookies)
                if !appCookie.isEmpty { requestCookie = appCookie }
            }
        }
        let body: [String: Any] = [
            "comm": comm,
            "req": [
                "module": "CDN.SrfCdnDispatchServer",
                "method": "GetCdnDispatch",
                "param": ["guid": guid, "calltype": 0, "userip": ""],
            ],
            "req_0": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": param,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:80.0) Gecko/20100101 Firefox/80.0", forHTTPHeaderField: "User-Agent")
        req.setValue(requestCookie, forHTTPHeaderField: "Cookie")

        do {
            let (respData, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let root = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let req0 = root["req_0"] as? [String: Any],
                  let r0Data = req0["data"] as? [String: Any],
                  let infos = r0Data["midurlinfo"] as? [[String: Any]],
                  var purl = (infos.first?["purl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !purl.isEmpty
            else { return nil }

            if purl.hasPrefix("http://") || purl.hasPrefix("https://") {
                return URL(string: httpsURL(purl))
            }
            let sip0 = (r0Data["sip"] as? [String] ?? []).map(httpsURL).first { $0.hasPrefix("https://") }
            let sip1 = ((root["req"] as? [String: Any])?["data"] as? [String: Any])?["sip"] as? [String] ?? []
            var host = sip0 ?? sip1.map(httpsURL).first { $0.hasPrefix("https://") } ?? "https://isure.stream.qqmusic.qq.com/"
            if !host.hasSuffix("/") { host += "/" }
            while purl.hasPrefix("/") { purl.removeFirst() }
            return URL(string: host + purl)
        } catch {
            return nil
        }
    }

    // Lyric lookup must not register search results as playback tracks.
    func lyricCandidates(query: String) async -> [(mid: String, track: Track)] {
        let rows = await searchSongRows(query: query, limit: 10, cookieOverride: "") ?? []
        return rows.enumerated().compactMap { index, row in
            guard let track = decodeQQTrack(row, fallbackIndex: index, register: false) else { return nil }
            return (QQSearchMetadata.mid(row), track)
        }
    }

    func fetchLyrics(songmid: String) async -> LyricResponse? {
        await Self.fetchPlayLyrics(songmid: songmid, cookieHeader: effectiveCookieHeader)
    }

    /// 优先通过 `musicu.fcg` 的 `GetPlayLyricInfo` 拉取 QQ 歌词（含完整翻译 `trans` 与罗马音 `roma`），
    /// 失败或无内容时回落旧接口 `fcg_query_lyric_new.fcg`。
    nonisolated static func fetchPlayLyrics(songmid: String, cookieHeader: String = "") async -> LyricResponse? {
        let smid = songmid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !smid.isEmpty else { return nil }

        if let modern = await fetchPlayLyricInfo(songmid: smid, cookieHeader: cookieHeader) {
            return modern
        }

        guard let encoded = smid.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=\(encoded)&format=json&nobase64=1&g_tk=5381") else { return nil }
        var fallbackReq = URLRequest(url: url, timeoutInterval: 6)
        fallbackReq.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        fallbackReq.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        if !cookieHeader.isEmpty { fallbackReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        guard let (fallbackData, _) = try? await URLSession.shared.data(for: fallbackReq),
              let root = try? JSONSerialization.jsonObject(with: fallbackData) as? [String: Any] else { return nil }
        let lyric = unescapeHTML(root["lyric"] as? String ?? "")
        let trans = unescapeHTML(root["trans"] as? String ?? "")
        guard !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return LyricResponse(
            lrc: .init(lyric: lyric),
            tlyric: trans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .init(lyric: trans),
            romalrc: nil,
            yrc: nil,
            ytlrc: nil,
            yromalrc: nil,
            lyricUser: nil,
            transUser: nil,
            nolyric: nil,
            uncollected: nil
        )
    }

    private nonisolated static func fetchPlayLyricInfo(songmid: String, cookieHeader: String) async -> LyricResponse? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return nil }
        let body: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "music.musichallSong.PlayLyricInfo",
                "method": "GetPlayLyricInfo",
                "param": [
                    "songMID": songmid, "songID": 0,
                    "lyric": 1, "trans": 1, "roma": 1,
                    "qrc": 0, "crypt": 0,
                    "lrc_t": 0, "qrc_t": 0, "trans_t": 0, "roma_t": 0,
                ],
            ],
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        if !cookieHeader.isEmpty { req.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reqObj = root["req"] as? [String: Any],
              let d = reqObj["data"] as? [String: Any] else { return nil }

        let lyric = decodeQQLyricField(d["lyric"] as? String)
        guard !lyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let trans = decodeQQLyricField(d["trans"] as? String)
        let roma = decodeQQLyricField(d["roma"] as? String)
        return LyricResponse(
            lrc: .init(lyric: lyric),
            tlyric: trans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .init(lyric: trans),
            romalrc: roma.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .init(lyric: roma),
            yrc: nil,
            ytlrc: nil,
            yromalrc: nil,
            lyricUser: nil,
            transUser: nil,
            nolyric: nil,
            uncollected: nil
        )
    }

    private nonisolated static func decodeQQLyricField(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        if !raw.contains("["),
           let decoded = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
           let text = String(data: decoded, encoding: .utf8), !text.isEmpty {
            return unescapeHTML(text)
        }
        return unescapeHTML(raw)
    }

    nonisolated static func unescapeHTML(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        return raw
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#10;", with: "\n")
            .replacingOccurrences(of: "&#13;", with: "\r")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: - Home / Explore / FM / Search / Comments (Isolated QQ Mode)

    private func postMusicu(_ body: [String: Any], cookieOverride: String? = nil) async -> [String: Any]? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let data = try? JSONSerialization.data(withJSONObject: body)
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        // 搜索服务对 JSON POST 返回业务码 2001。仅公开搜索参数放入 data，登录信息仍走请求头。
        if let search = body["req"] as? [String: Any],
           search["method"] as? String == "DoSearchForQQMusicDesktop" {
            guard let payload = String(data: data, encoding: .utf8)?
                .addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let searchURL = URL(string: url.absoluteString + "?data=" + payload) else { return nil }
            req.url = searchURL
        } else {
            req.httpMethod = "POST"
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(cookieOverride ?? (effectiveCookieHeader), forHTTPHeaderField: "Cookie")
        do {
            let (respData, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: respData) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func decodeQQTrack(_ s: [String: Any], fallbackIndex: Int, register: Bool = true) -> Track? {
        let mid = (s["mid"] as? String ?? s["songmid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty else { return nil }
        let mediaMid = Self.mediaIdentifier(s, fallback: mid)
        let rawId = Self.intValue(s["id"] ?? s["songid"])
        let id = rawId > 0 ? rawId : (abs(mid.hashValue) % 1_000_000_000 + 1_000_000_000)
        let name = s["name"] as? String ?? s["songname"] as? String ?? "未知歌曲"
        let singers = (s["singer"] as? [[String: Any]] ?? []).map { sg -> [String: Any] in
            ["id": sg["id"] as? Int ?? 0, "name": sg["name"] as? String ?? "", "qqMid": sg["mid"] as? String ?? sg["singermid"] as? String ?? ""]
        }
        let albumObj = s["album"] as? [String: Any]
        let albumId = [albumObj?["id"], s["albumid"], s["albumId"], s["albumID"]]
            .compactMap { Int(Self.stringValue($0)) }.first { $0 > 0 } ?? 0
        let albumName = [albumObj?["name"], albumObj?["title"], s["albumname"], s["albumName"]]
            .map { Self.stringValue($0) }.first { !$0.isEmpty } ?? ""
        let artwork = QQAlbumArtwork(s)
        let albumMid = artwork.mid
        let cover = artwork.cover
        let dt = QQSearchMetadata.seconds(s) * 1000
        let trackJSON: [String: Any] = [
            "id": id,
            "name": name,
            "ar": singers,
            "al": ["id": albumId, "name": albumName, "picUrl": cover, "qqMid": albumMid],
            "dt": dt,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: trackJSON),
              let track = try? JSONDecoder().decode(Track.self, from: data)
        else { return nil }
        if register { registerTrack(id: track.id, mid: mid, mediaMid: mediaMid) }
        return track
    }

    private static func categoryId(for name: String) -> Int {
        switch name {
        case "华语": return 165
        case "流行": return 6
        case "摇滚": return 11
        case "民谣": return 28
        case "电子": return 24
        case "轻音乐": return 15
        case "影视原声": return 133
        case "ACG": return 39
        case "欧美": return 167
        case "日语": return 169
        case "韩语": return 168
        case "说唱": return 18
        case "古风": return 194
        case "爵士": return 12
        case "古典": return 13
        default: return 10000000
        }
    }

    private func fetchDissByTag(categoryId: Int, sortId: Int, sin: Int, ein: Int) async -> [PlaylistSummary] {
        let header = effectiveCookieHeader
        let url = "https://c.y.qq.com/splcloud/fcgi-bin/fcg_get_diss_by_tag.fcg?picmid=1&rnd=\(Double.random(in: 0...1))&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&categoryId=\(categoryId)&sortId=\(sortId)&sin=\(sin)&ein=\(ein)"
        guard let root = await Self.httpGetJSON(url, cookieHeader: header, referer: "https://y.qq.com/"),
              let data = root["data"] as? [String: Any],
              let list = data["list"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { item in
            let id = Self.stringValue(item["dissid"])
            guard !id.isEmpty else { return nil }
            return PlaylistSummary(
                id: id,
                name: Self.unescapeHTML(item["dissname"] as? String ?? "QQ 音乐歌单"),
                coverURL: Self.httpsURL(item["imgurl"] as? String ?? ""),
                trackCount: item["song_cnt"] as? Int ?? 0
            )
        }
    }

    private func fetchTopLists() async -> [PlaylistSummary] {
        let header = effectiveCookieHeader
        guard let root = await Self.httpGetJSON("https://c.y.qq.com/v8/fcg-bin/fcg_myqq_toplist.fcg?format=json", cookieHeader: header, referer: "https://y.qq.com/"),
              let data = root["data"] as? [String: Any],
              let list = data["topList"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { item in
            let id = Self.stringValue(item["id"])
            guard !id.isEmpty else { return nil }
            return PlaylistSummary(
                id: id,
                name: item["topTitle"] as? String ?? "QQ 音乐榜单",
                coverURL: Self.httpsURL(item["picUrl"] as? String ?? ""),
                trackCount: 0,
                isToplist: true
            )
        }
    }

    func fetchHomeData() async -> (playlists: [PlaylistSummary], charts: [PlaylistSummary], newSongs: [Track], newAlbums: [AlbumSummary], topArtists: [ArtistSummary]) {
        let scope = homeAccountUin
        async let playlistsTask = fetchDissByTag(categoryId: 10000000, sortId: 5, sin: 0, ein: 15)
        async let chartsTask = fetchTopLists()
        async let muTask = postMusicu([
            "comm": ["ct": 24],
            "new_song": ["module": "newsong.NewSongServer", "method": "get_new_song_info", "param": ["type": 5]],
            "new_album": ["module": "newalbum.NewAlbumServer", "method": "get_new_album_info", "param": ["area": 1, "sin": 0, "num": 16]],
            "singers": ["module": "music.musichallSinger.SingerList", "method": "GetSingerListIndex", "param": ["area": -100, "sex": -100, "genre": -100, "index": -100, "sin": 0, "cur_page": 1]],
        ])
        let (playlists, charts, mu) = await (playlistsTask, chartsTask, muTask)
        var songs: [Track] = []
        if let ns = mu?["new_song"] as? [String: Any],
           let data = ns["data"] as? [String: Any],
           let list = data["songlist"] as? [[String: Any]] {
            for (idx, item) in list.prefix(24).enumerated() {
                if let t = decodeQQTrack(item, fallbackIndex: idx) { songs.append(t) }
            }
        }
        var newAlbums: [AlbumSummary] = []
        if let na = mu?["new_album"] as? [String: Any],
           let data = na["data"] as? [String: Any],
           let list = data["albums"] as? [[String: Any]] {
            newAlbums = list.compactMap { a -> AlbumSummary? in
                let mid = (a["mid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !mid.isEmpty else { return nil }
                let singers = a["singers"] as? [[String: Any]] ?? []
                let artist = singers.first?["name"] as? String ?? ""
                return AlbumSummary(
                    id: mid,
                    mid: mid,
                    name: a["name"] as? String ?? "未知专辑",
                    artistName: artist,
                    coverURL: "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(mid).jpg"
                )
            }
        }
        var topArtists: [ArtistSummary] = []
        if let sg = mu?["singers"] as? [String: Any],
           let data = sg["data"] as? [String: Any],
           let list = data["singerlist"] as? [[String: Any]] {
            topArtists = list.prefix(12).compactMap { item -> ArtistSummary? in
                let smid = (item["singer_mid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !smid.isEmpty else { return nil }
                let pic = Self.httpsURL(item["singer_pic"] as? String ?? "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(smid).jpg")
                return ArtistSummary(
                    id: smid,
                    mid: smid,
                    name: item["singer_name"] as? String ?? "未知歌手",
                    coverURL: pic
                )
            }
        }
        if scope == homeAccountUin {
            storeCachedHomeData(playlists: playlists, charts: charts, newSongs: songs, newAlbums: newAlbums, topArtists: topArtists, scope: scope)
        }
        return (playlists, charts, songs, newAlbums, topArtists)
    }

    func fetchExplore(category: String, offset: Int) async -> (playlists: [PlaylistSummary], more: Bool) {
        let scope = homeAccountUin
        if category == "排行榜" {
            let list = await fetchTopLists()
            if offset == 0, scope == homeAccountUin, !Task.isCancelled { storeCachedExplore(category: category, playlists: list) }
            return (list, false)
        }
        let catId = Self.categoryId(for: category)
        let sortId = category == "精品歌单" ? 2 : 5
        let list = await fetchDissByTag(categoryId: catId, sortId: sortId, sin: offset, ein: offset + 29)
        if offset == 0, scope == homeAccountUin, !Task.isCancelled { storeCachedExplore(category: category, playlists: list) }
        return (list, list.count >= 30)
    }

    func fetchToplistDetail(topId: String) async throws -> PlaylistDetail {
        let header = effectiveCookieHeader
        let url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg?format=json&page=detail&type=top&topid=\(topId)&song_begin=0&song_num=100"
        guard let root = await Self.httpGetJSON(url, cookieHeader: header, referer: "https://y.qq.com/") else {
            return PlaylistDetail(tracks: [], playCount: 0, description: "")
        }
        let info = root["topinfo"] as? [String: Any]
        let playCount = info?["listennum"] as? Int ?? 0
        let desc = Self.unescapeHTML(info?["info"] as? String ?? "")
        let songlist = root["songlist"] as? [[String: Any]] ?? []
        var tracks: [Track] = []
        for (idx, item) in songlist.enumerated() {
            if let d = item["data"] as? [String: Any], let t = decodeQQTrack(d, fallbackIndex: idx) {
                tracks.append(t)
            }
        }
        let detail = PlaylistDetail(tracks: tracks, playCount: playCount, description: desc)
        if !tracks.isEmpty { storePlaylistDetailCache(id: "top-\(topId)", detail: detail) }
        return detail
    }

    private static func dailyDateKey() -> String {
        let shifted = Date().addingTimeInterval(-6 * 3600)
        let cal = Calendar.current
        let c = cal.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", c.year ?? 2026, c.month ?? 1, c.day ?? 1)
    }

    func cachedDailyTracks() -> [Track]? {
        let scope = homeAccountUin
        let file = Self.playlistCacheDir.appendingPathComponent("daily-v2-\(scope)-\(Self.dailyDateKey()).json")
        guard let data = try? Data(contentsOf: file),
              let entries = try? JSONDecoder().decode([CachedTrackEntry].self, from: data),
              !entries.isEmpty
        else { return nil }
        for entry in entries {
            registerTrack(id: entry.track.id, mid: entry.mid, mediaMid: entry.mediaMid)
        }
        return entries.map(\.track)
    }

    private func dailyAccountCredentials(for scope: String) -> (id: String, cookies: [String: String])? {
        if scope != "0", let rec = records.first(where: { $0.uin == scope }), Self.hasCredential(in: rec.cookies) {
            let strID = (rec.cookies["str_musicid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (strID.isEmpty ? rec.uin : strID, rec.cookies)
        }
        if isLoggedIn, let rec = records.first(where: { $0.uin == activeUin }), Self.hasCredential(in: rec.cookies) {
            let strID = (rec.cookies["str_musicid"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (strID.isEmpty ? rec.uin : strID, rec.cookies)
        }
        return nil
    }

    private func fetchOfficialDailyTracks(scope: String) async -> [Track] {
        guard let cred = dailyAccountCredentials(for: scope) else { return [] }
        let param: [String: Any] = ["dirid": 202, "optype": 3, "tag": 1, "userinfo": 0, "pic_dpi": 800]
        if let appData = await Self.postAppMusicu(
            module: "music.srfDissInfo.aiDissInfo",
            method: "uniform_get_Dissinfo",
            param: param,
            uin: cred.id,
            cookies: cred.cookies
        ), let list = appData["songlist"] as? [[String: Any]], !list.isEmpty {
            let parsed = list.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
            if !parsed.isEmpty { return parsed }
        }
        // Fallback via device collectionRPC with account authst + Cookie (matches coda-plugins)
        let key = Self.loginKey(from: cred.cookies)
        if !key.isEmpty, let dev = try? await readyCollectionDevice() {
            let commOverrides: [String: Any] = [
                "qq": cred.id,
                "authst": key,
                "tmeLoginType": Self.loginType(from: cred.cookies),
            ]
            if let data = try? await collectionRPC(
                dev: dev,
                module: "music.srfDissInfo.aiDissInfo",
                method: "uniform_get_Dissinfo",
                param: param,
                commOverrides: commOverrides,
                cookieHeader: Self.appCookieHeader(uin: cred.id, cookies: cred.cookies)
            ), let list = data["songlist"] as? [[String: Any]], !list.isEmpty {
                let parsed = list.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
                if !parsed.isEmpty { return parsed }
            }
        }
        return []
    }

    func fetchDailyTracks(force: Bool = false) async -> [Track] {
        if !force, let cached = cachedDailyTracks(), !cached.isEmpty {
            return cached
        }
        let scope = homeAccountUin
        let dateKey = Self.dailyDateKey()
        var combined = await fetchOfficialDailyTracks(scope: scope)
        if combined.isEmpty {
            let poolIDs = ["26", "27", "4", "62"]
            var seen = Set<Int>()
            for topId in poolIDs.shuffled().prefix(2) {
                if let detail = try? await fetchToplistDetail(topId: topId) {
                    for t in detail.tracks.shuffled() where seen.insert(t.id).inserted {
                        combined.append(t)
                        if combined.count >= 30 { break }
                    }
                }
                if combined.count >= 30 { break }
            }
        }
        guard !combined.isEmpty, scope == homeAccountUin else { return [] }
        let entries: [CachedTrackEntry] = combined.map { t in
            let meta = trackRegistry[t.id]
            return CachedTrackEntry(track: t, mid: meta?.mid ?? "", mediaMid: meta?.mediaMid ?? "")
        }
        let dir = Self.playlistCacheDir
        let prefix = "daily-v2-\(scope)-"
        if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in existing where f.lastPathComponent.hasPrefix(prefix) || f.lastPathComponent.hasPrefix("daily-\(scope)-") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("\(prefix)\(dateKey).json"), options: .atomic)
        }
        persistTrackRegistry()
        return combined
    }

    private struct LocalPlayEntry: Codable {
        let track: Track
        let mid: String
        let mediaMid: String
        var timestamps: [TimeInterval]
    }

    private func playCountsFileURL(for targetUin: String) -> URL {
        Self.playlistCacheDir.appendingPathComponent("play-counts-\(targetUin).json")
    }

    private func loadLocalPlayCounts(for targetUin: String) -> [Int: LocalPlayEntry] {
        guard !targetUin.isEmpty,
              let data = try? Data(contentsOf: playCountsFileURL(for: targetUin)),
              let decoded = try? JSONDecoder().decode([Int: LocalPlayEntry].self, from: data)
        else { return [:] }
        for entry in decoded.values {
            registerTrack(id: entry.track.id, mid: entry.mid, mediaMid: entry.mediaMid)
        }
        return decoded
    }

    func recordPlay(track: Track) {
        guard isActivePlatform, !activeUin.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        var map = loadLocalPlayCounts(for: activeUin)
        let meta = trackRegistry[track.id]
        if var existing = map[track.id] {
            if let last = existing.timestamps.last, now - last < 15 { return }
            existing.timestamps.append(now)
            if existing.timestamps.count > 200 {
                existing.timestamps = Array(existing.timestamps.suffix(200))
            }
            map[track.id] = LocalPlayEntry(
                track: track,
                mid: meta?.mid ?? existing.mid,
                mediaMid: meta?.mediaMid ?? existing.mediaMid,
                timestamps: existing.timestamps
            )
        } else {
            map[track.id] = LocalPlayEntry(
                track: track,
                mid: meta?.mid ?? "",
                mediaMid: meta?.mediaMid ?? "",
                timestamps: [now]
            )
        }
        let dir = Self.playlistCacheDir
        if let data = try? JSONEncoder().encode(map) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: playCountsFileURL(for: activeUin), options: .atomic)
        }
    }

    func fetchListeningRank(week: Bool) async -> [PlayRecord] {
        guard isLoggedIn else { return [] }
        let now = Date().timeIntervalSince1970
        let weekCutoff = now - 7 * 24 * 3600
        var merged: [Int: (track: Track, count: Int, lastTime: TimeInterval)] = [:]

        // 1. Query QQ Music cloud recent play history (music.musicasset.PlayRecentlyRead/GetPlayRecentlyInfo)
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlayRecentlyRead",
                "method": "GetPlayRecentlyInfo",
                "param": [
                    "requestCnt": 500,
                    "type": 2,
                    "updateTime": 0,
                    "lastTime": 0,
                ],
            ],
        ]
        if let res = await postMusicu(payload),
           let req0 = res["req_0"] as? [String: Any],
           let data = req0["data"] as? [String: Any] {
            let list = (data["songList"] as? [[String: Any]])
                ?? (data["songlist"] as? [[String: Any]])
                ?? (data["list"] as? [[String: Any]])
                ?? []
            for (idx, item) in list.enumerated() {
                let rawTrack = (item["track"] as? [String: Any])
                    ?? (item["songInfo"] as? [String: Any])
                    ?? (item["song"] as? [String: Any])
                    ?? item
                guard let track = decodeQQTrack(rawTrack, fallbackIndex: idx) else { continue }
                let rawLast = (item["lastTime"] as? Double)
                    ?? Double(item["lastTime"] as? Int ?? item["playTime"] as? Int ?? 0)
                let lastSec = rawLast > 10_000_000_000 ? rawLast / 1000.0 : rawLast
                let cnt = max(1, (item["listenCnt"] as? Int) ?? (item["playCnt"] as? Int) ?? (item["count"] as? Int) ?? 1)
                if week && lastSec > 0 && lastSec < weekCutoff { continue }
                if let prev = merged[track.id] {
                    merged[track.id] = (track, max(prev.count, cnt), max(prev.lastTime, lastSec))
                } else {
                    merged[track.id] = (track, cnt, lastSec)
                }
            }
        }

        // 2. Merge with accurate local play records
        let localMap = loadLocalPlayCounts(for: activeUin)
        for (id, entry) in localMap {
            let validTS = week ? entry.timestamps.filter { $0 >= weekCutoff } : entry.timestamps
            let c = validTS.count
            guard c > 0 else { continue }
            let last = validTS.last ?? 0
            if let prev = merged[id] {
                merged[id] = (prev.track, max(prev.count, c), max(prev.lastTime, last))
            } else {
                merged[id] = (entry.track, c, last)
            }
        }

        return merged.values
            .sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.lastTime > b.lastTime
            }
            .prefix(100)
            .map { PlayRecord(song: $0.track, playCount: $0.count) }
    }

    func fetchRecentPlays(limit: Int = 200) async -> [RecentPlay] {
        guard isLoggedIn else { return [] }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlayRecentlyRead",
                "method": "GetPlayRecentlyInfo",
                "param": [
                    "requestCnt": min(max(limit, 50), 500),
                    "type": 2,
                    "updateTime": 0,
                    "lastTime": 0,
                ],
            ],
        ]
        var rows: [(song: Track, playedAt: Date)] = []
        var seen = Set<Int>()
        if let res = await postMusicu(payload),
           let req0 = res["req_0"] as? [String: Any],
           let data = req0["data"] as? [String: Any] {
            let list = (data["songList"] as? [[String: Any]])
                ?? (data["songlist"] as? [[String: Any]])
                ?? (data["list"] as? [[String: Any]])
                ?? []
            for (idx, item) in list.enumerated() {
                let rawTrack = (item["track"] as? [String: Any])
                    ?? (item["songInfo"] as? [String: Any])
                    ?? (item["song"] as? [String: Any])
                    ?? item
                guard let track = decodeQQTrack(rawTrack, fallbackIndex: idx),
                      seen.insert(track.id).inserted else { continue }
                let rawLast = (item["lastTime"] as? Double)
                    ?? Double(item["lastTime"] as? Int ?? item["playTime"] as? Int ?? 0)
                let lastSec = rawLast > 10_000_000_000 ? rawLast / 1000.0 : rawLast
                let playedAt = lastSec > 0 ? Date(timeIntervalSince1970: lastSec) : Date().addingTimeInterval(-Double(idx))
                rows.append((track, playedAt))
            }
        }
        return Array(rows.sorted { $0.playedAt > $1.playedAt }.prefix(max(1, limit)).map { RecentPlay(song: $0.song, playedAt: $0.playedAt) })
    }

    private var fmRadarPage = 1

    private func fetchQQPersonalizedFMTracks(scope: String) async -> [Track] {
        guard let cred = dailyAccountCredentials(for: scope) else { return [] }
        let key = Self.loginKey(from: cred.cookies)
        let dev = !key.isEmpty ? (try? await readyCollectionDevice()) : nil
        let commOverrides: [String: Any] = [
            "qq": cred.id,
            "authst": key,
            "tmeLoginType": Self.loginType(from: cred.cookies),
        ]
        let cookieHeader = Self.appCookieHeader(uin: cred.id, cookies: cred.cookies)

        func invoke(module: String, method: String, param: [String: Any]) async -> [String: Any]? {
            if let dev, !key.isEmpty,
               let data = try? await collectionRPC(
                dev: dev, module: module, method: method, param: param,
                commOverrides: commOverrides, cookieHeader: cookieHeader
               ) {
                return data
            }
            return await Self.postAppMusicu(module: module, method: method, param: param, uin: cred.id, cookies: cred.cookies)
        }

        // 1) 官方「雷达漫游」个性化接口（music.recommend.TrackRelationServer.GetRadarSong）
        let page = fmRadarPage
        if let radar = await invoke(
            module: "music.recommend.TrackRelationServer",
            method: "GetRadarSong",
            param: ["Page": page, "ReqType": 0, "FavSongs": [], "EntranceSongs": []]
        ), let vec = radar["VecSongs"] as? [[String: Any]], !vec.isEmpty {
            let tracks = vec.enumerated().compactMap { idx, row -> Track? in
                guard let trackObj = row["Track"] as? [String: Any] else { return nil }
                return decodeQQTrack(trackObj, fallbackIndex: idx)
            }
            if !tracks.isEmpty {
                fmRadarPage = (radar["HasMore"] as? Bool == true && page < 50) ? (page + 1) : 1
                return tracks
            }
        }

        // 2) 官方「猜你喜欢」电台（id=99，music.radioProxy.MbTrackRadioSvr.get_radio_track）
        if let guess = await invoke(
            module: "music.radioProxy.MbTrackRadioSvr",
            method: "get_radio_track",
            param: ["id": 99, "firstplay": 1, "num": 15]
        ), let rows = guess["tracks"] as? [[String: Any]], !rows.isEmpty {
            let tracks = rows.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
            if !tracks.isEmpty { return tracks }
        }

        // 3) 每日 30 首个性化兜底
        let daily = await fetchOfficialDailyTracks(scope: scope)
        if !daily.isEmpty { return daily.shuffled() }
        return []
    }

    func fetchFMTracks() async -> [Track] {
        let scope = homeAccountUin
        let personalized = await fetchQQPersonalizedFMTracks(scope: scope)
        if !personalized.isEmpty { return personalized }
        let topId = ["26", "27", "4", "62"].randomElement() ?? "26"
        let detail = (try? await fetchToplistDetail(topId: topId)) ?? PlaylistDetail(tracks: [], playCount: 0, description: "")
        return Array(detail.tracks.shuffled().prefix(20))
    }

    // 完整搜索偶尔返回 2001。搜索建议仅含单曲、歌手、专辑，沿用各自的 MID。
    private func searchSuggestions(_ query: String, kind: String) async -> [[String: Any]]? {
        guard !Task.isCancelled,
              let key = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?format=json&key=" + key)
        else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["data"] as? [String: Any],
              let section = result[kind] as? [String: Any],
              let rows = section["itemlist"] as? [[String: Any]] else { return nil }
        return rows.map { row in
            var item = row
            let singer = row["singer"] as? String ?? ""
            item["singerName"] = kind == "singer" ? Self.stringValue(row["name"]) : singer
            item["id"] = Int(Self.stringValue(row["id"]))
            if kind == "song" { item["singer"] = singer.split(separator: "/").map { ["name": String($0)] } }
            return item
        }
    }

    private func searchSongRows(query: String, limit: Int, cookieOverride: String? = nil) async -> [[String: Any]]? {
        let res = await postMusicu([
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": ["query": query, "search_type": 0, "num_per_page": min(max(limit, 10), 50), "page_num": 1, "grp": 1, "remoteplace": "txt.newclient.top"],
            ],
        ], cookieOverride: cookieOverride)
        let list: [[String: Any]]
        if let req = res?["req"] as? [String: Any],
              let data = req["data"] as? [String: Any],
              let body = data["body"] as? [String: Any],
              let songObj = body["song"] as? [String: Any],
              let rows = songObj["list"] as? [[String: Any]], !rows.isEmpty {
            list = rows
        } else if let suggestions = await searchSuggestions(query, kind: "song") {
            list = suggestions
        } else { return nil }
        return list
    }

    private func completeSearchSongs(_ rows: [[String: Any]]) async -> [[String: Any]] {
        let mids = rows.filter(QQSearchMetadata.needsDetail).map(QQSearchMetadata.mid).filter { !$0.isEmpty }
        var details: [String: [String: Any]] = [:]
        for start in stride(from: 0, to: mids.count, by: 5) {
            guard !Task.isCancelled else { return [] }
            let batch = mids.dropFirst(start).prefix(5)
            var payload: [String: Any] = ["comm": ["ct": 19, "cv": 1859, "uin": 0]]
            for (index, mid) in batch.enumerated() {
                payload["d\(index)"] = ["module": "music.pf_song_detail_svr",
                    "method": "get_song_detail_yqq", "param": ["song_mid": mid]] as [String: Any]
            }
            guard let response = await Self.postMusicuRaw(payload, cookieHeader: "") else { break }
            for (index, mid) in batch.enumerated() {
                guard let entry = response["d\(index)"] as? [String: Any],
                      let data = entry["data"] as? [String: Any],
                      let info = data["track_info"] as? [String: Any],
                      QQSearchMetadata.mid(info) == mid else { continue }
                details[mid] = info
            }
        }
        return rows.map { row in
            guard let info = details[QQSearchMetadata.mid(row)] else { return row }
            return QQSearchMetadata.merging(row, detail: info)
        }
    }

    func searchSongs(query: String, limit: Int = 30) async -> [Track] {
        let tracks = (try? await matchingSongs(query: query, limit: limit)) ?? []
        // A result page may contain a complete album only on one of its songs.
        var byAlbum: [Int: AlbumRef] = [:]
        for track in tracks where track.album.id > 0 && track.album.picUrl?.isEmpty == false {
            byAlbum[track.album.id] = track.album
        }
        return tracks.map { track in
            guard let album = byAlbum[track.album.id] else { return track }
            return track.fillingQQArtwork(from: album)
        }
    }

    func matchingSongs(query: String, limit: Int) async throws -> [Track] {
        guard let rows = await searchSongRows(query: query, limit: limit) else { throw URLError(.badServerResponse) }
        let complete = await completeSearchSongs(rows)
        return complete.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset) }
    }

    func hotSearchWords(limit: Int = 20) async -> (words: [String], covers: [String: String]) {
        var seen = Set<String>()
        func dedupe(_ raw: [String]) -> [String] {
            Array(raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
                .prefix(max(limit, 1)))
        }
        let payload: [String: Any] = [
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "tencent_musicsoso_hotkey.HotkeyService",
                "method": "GetHotkeyForQQMusicMobile",
                "param": ["search_id": "", "remoteplace": "txt.newclient.top"],
            ],
        ]
        if let res = await postMusicu(payload),
           let req = res["req"] as? [String: Any],
           let data = req["data"] as? [String: Any],
           let vec = data["vec_hotkey"] as? [[String: Any]] {
            var covers: [String: String] = [:]
            let words = dedupe(vec.compactMap { item -> String? in
                let word = ["query", "title"].map { Self.stringValue(item[$0]) }.first { !$0.isEmpty }
                guard let word else { return nil }
                let cover = QQAlbumArtwork(item).cover
                if !cover.isEmpty { covers[word] = cover }
                return word
            })
            if !words.isEmpty { return (words, covers) }
        }
        if let url = URL(string: "https://c.y.qq.com/splcloud/fcgi-bin/gethotkey.fcg?format=json&inCharset=utf8&outCharset=utf-8") {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
            req.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
            if let (respData, response) = try? await URLSession.shared.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
               let data = json["data"] as? [String: Any],
               let list = data["hotkey"] as? [[String: Any]] {
                let words = dedupe(list.compactMap { $0["k"] as? String })
                if !words.isEmpty { return (words, [:]) }
            }
        }
        return ([], [:])
    }

    func savedPlaybackAccounts() -> [SavedPlaybackAccount] {
        records.compactMap { record in
            guard !record.uin.isEmpty, !record.cookies.isEmpty else { return nil }
            return SavedPlaybackAccount(platform: .qq, id: record.uin,
                                        isMember: SavedPlaybackAccount.memberBadge(record.vipBadge), credentials: record.cookies)
        }
    }

    /// canonical 档位 → QQ 文件名前缀序列（从目标档开始逐级下降）。
    fileprivate static func tierPrefixes(for quality: AudioQuality?) -> [(prefix: String, ext: String, level: String)] {
        let all: [(String, String, String)] = [
            ("AI00", "flac", "jymaster"), ("Q000", "flac", "jyeffect"), ("RS01", "flac", "hires"),
            ("F000", "flac", "lossless"), ("M800", "mp3", "exhigh"), ("M500", "mp3", "standard"), ("C400", "m4a", "standard"),
        ]
        let start: Int
        switch quality {
        case .some(.jymaster): start = 0
        case .some(.sky), .some(.jyeffect): start = 1
        case .some(.hires): start = 2
        case .some(.lossless): start = 3
        case .some(.exhigh), .some(.higher): start = 4
        default: start = 5
        }
        return all[start...].map { (prefix: $0.0, ext: $0.1, level: $0.2) }
    }

    /// 借源时按所选档位取地址（拿不到才逐级下降）。
    func playbackFromSavedAccount(_ account: SavedPlaybackAccount, track: Track, query: String,
                                  quality: AudioQuality? = nil,
                                  allowCrossScriptArtist: Bool = false) async -> ResolvedAudio? {
        let tiers = Self.tierPrefixes(for: quality)
        let cookie = Self.buildCookieHeader(account.credentials)
        guard !cookie.isEmpty else { return nil }
        let rows = await searchSongRows(query: query, limit: 10, cookieOverride: cookie) ?? []
        for (index, song) in rows.enumerated() {
            guard let candidate = decodeQQTrack(song, fallbackIndex: index, register: false),
                  PlaybackTrackMatch.matches(track, candidate, allowCrossScriptArtist: allowCrossScriptArtist),
                  let mid = (song["mid"] ?? song["songmid"]) as? String, !mid.isEmpty else { continue }
            let file = song["file"] as? [String: Any]
            let variant = (file?["media_mid"] ?? song["strMediaMid"]) as? String ?? mid
            let media = variant.isEmpty ? mid : variant
            for tier in tiers {
                if let url = await Self.requestVkeyURL(songmid: mid, filename: tier.prefix + media + "." + tier.ext,
                    uin: account.id, guid: guid(), cookieHeader: cookie, cookies: account.credentials),
                    !url.path.lowercased().contains("trial") {
                    return ResolvedAudio(url: url, fileType: tier.ext, level: tier.level)
                }
            }
            break
        }
        return nil
    }


    func searchPlaylists(query: String, limit: Int = 20) async -> [PlaylistSummary] {
        let res = await postMusicu([
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": ["query": query, "search_type": 3, "num_per_page": min(max(limit, 10), 40), "page_num": 1, "grp": 1, "remoteplace": "txt.newclient.top"],
            ],
        ])
        guard let req = res?["req"] as? [String: Any],
              let data = req["data"] as? [String: Any],
              let body = data["body"] as? [String: Any],
              let sl = body["songlist"] as? [String: Any],
              let list = sl["list"] as? [[String: Any]]
        else { return [] }
        return list.compactMap { item in
            let id = Self.stringValue(item["dissid"])
            guard !id.isEmpty else { return nil }
            return PlaylistSummary(
                id: id,
                name: Self.unescapeHTML(item["dissname"] as? String ?? "QQ 音乐歌单"),
                coverURL: Self.httpsURL(item["imgurl"] as? String ?? ""),
                trackCount: item["song_count"] as? Int ?? 0
            )
        }
    }

    func searchArtists(query: String, limit: Int = 20) async -> [ArtistSummary] {
        let res = await postMusicu([
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": ["query": query, "search_type": 1, "num_per_page": min(max(limit, 10), 40), "page_num": 1, "grp": 1, "remoteplace": "txt.newclient.top"],
            ],
        ])
        let list: [[String: Any]]
        if let req = res?["req"] as? [String: Any],
              let data = req["data"] as? [String: Any],
              let body = data["body"] as? [String: Any],
              let sg = body["singer"] as? [String: Any],
              let rows = sg["list"] as? [[String: Any]], !rows.isEmpty {
            list = rows
        } else if let suggestions = await searchSuggestions(query, kind: "singer") {
            list = suggestions
        } else { return [] }
        return list.compactMap { item in
            let mid = (item["singerMID"] as? String ?? item["mid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty else { return nil }
            let name = item["singerName"] as? String ?? item["name"] as? String ?? "未知歌手"
            let supplied = (item["singerPic"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let pic = Self.httpsURL(supplied.isEmpty ? "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(mid).jpg" : supplied)
            return ArtistSummary(id: mid, mid: mid, name: name, coverURL: pic)
        }
    }

    func searchAlbums(query: String, limit: Int = 20) async -> [AlbumSummary] {
        let res = await postMusicu([
            "comm": ["ct": 19, "cv": 1859, "uin": 0],
            "req": [
                "module": "music.search.SearchCgiService",
                "method": "DoSearchForQQMusicDesktop",
                "param": ["query": query, "search_type": 2, "num_per_page": min(max(limit, 10), 40), "page_num": 1, "grp": 1, "remoteplace": "txt.newclient.top"],
            ],
        ])
        let list: [[String: Any]]
        if let req = res?["req"] as? [String: Any],
              let data = req["data"] as? [String: Any],
              let body = data["body"] as? [String: Any],
              let alb = body["album"] as? [String: Any],
              let rows = alb["list"] as? [[String: Any]], !rows.isEmpty {
            list = rows
        } else if let suggestions = await searchSuggestions(query, kind: "album") {
            list = suggestions
        } else { return [] }
        return list.compactMap { item in
            let artwork = QQAlbumArtwork(item, albumResult: true)
            let mid = artwork.mid
            guard !mid.isEmpty else { return nil }
            let name = item["albumName"] as? String ?? item["name"] as? String ?? "未知专辑"
            let artist = item["singerName"] as? String ?? ""
            let pic = artwork.cover
            return AlbumSummary(id: mid, mid: mid, name: name, artistName: artist, coverURL: pic)
        }
    }

    func fetchAlbumDetail(albumMid: String) async -> AlbumDetail? {
        let mid = albumMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty else { return nil }
        let res = await postMusicu([
            "comm": ["ct": 24, "cv": 0],
            "info": [
                "module": "music.musichallAlbum.AlbumInfoServer",
                "method": "GetAlbumDetail",
                "param": ["albumMid": mid],
            ],
            "songs": [
                "module": "music.musichallAlbum.AlbumSongList",
                "method": "GetAlbumSongList",
                "param": ["albumMid": mid, "begin": 0, "num": 100, "order": 2],
            ],
        ])
        let infoData = (res?["info"] as? [String: Any])?["data"] as? [String: Any]
        let basic = infoData?["basicInfo"] as? [String: Any]
        let singerList = ((infoData?["singer"] as? [String: Any])?["singerList"] as? [[String: Any]]) ?? []
        let artistName = singerList.first?["name"] as? String ?? ""
        let albumName = basic?["albumName"] as? String ?? "未知专辑"
        let desc = Self.unescapeHTML(basic?["desc"] as? String ?? "")
        let songList = (((res?["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
        let tracks = songList.enumerated().compactMap { idx, item -> Track? in
            guard let info = item["songInfo"] as? [String: Any] else { return nil }
            return decodeQQTrack(info, fallbackIndex: idx)
        }
        let summary = AlbumSummary(
            id: mid,
            mid: mid,
            name: albumName,
            artistName: artistName,
            coverURL: "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(mid).jpg"
        )
        return AlbumDetail(album: summary, description: desc, songs: tracks)
    }

    func fetchArtistDetail(singerMid: String) async -> ArtistDetail? {
        let smid = singerMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !smid.isEmpty else { return nil }
        let res = await postMusicu([
            "comm": ["ct": 24, "cv": 0],
            "songs": [
                "module": "musichall.song_list_server",
                "method": "GetSingerSongList",
                "param": ["singerMid": smid, "order": 1, "number": 60, "begin": 0],
            ],
            "albums": [
                "module": "music.musichallAlbum.AlbumListServer",
                "method": "GetAlbumList",
                "param": ["singerMid": smid, "order": 0, "number": 40, "begin": 0],
            ],
        ])
        let sData = (res?["songs"] as? [String: Any])?["data"] as? [String: Any]
        let sList = (sData?["songList"] as? [[String: Any]]) ?? []
        let totalSongs = sData?["totalNum"].map(Self.intValue) ?? 0
        guard !sList.isEmpty else { return nil }
        var singerName = ""
        var tracks: [Track] = []
        var seenSongIDs: Set<Int> = []
        for (idx, item) in sList.enumerated() {
            guard let info = item["songInfo"] as? [String: Any] else { continue }
            if singerName.isEmpty, let sgs = info["singer"] as? [[String: Any]] {
                singerName = sgs.first(where: { ($0["mid"] as? String) == smid })?["name"] as? String
                    ?? sgs.first?["name"] as? String ?? ""
            }
            if let t = decodeQQTrack(info, fallbackIndex: idx), seenSongIDs.insert(t.id).inserted { tracks.append(t) }
        }
        // QQ 音乐 GetSingerSongList 单页上限为 30 首，若首屏不足 50 首自动补拉下一页。
        var songBegin = sList.count
        while tracks.count < 50 && (totalSongs <= 0 || songBegin < totalSongs) {
            let nextRes = await postMusicu([
                "comm": ["ct": 24, "cv": 0],
                "songs": [
                    "module": "musichall.song_list_server",
                    "method": "GetSingerSongList",
                    "param": ["singerMid": smid, "order": 1, "number": 30, "begin": songBegin],
                ],
            ])
            let nextList = (((nextRes?["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
            if nextList.isEmpty { break }
            var added = 0
            for (idx, item) in nextList.enumerated() {
                guard let info = item["songInfo"] as? [String: Any] else { continue }
                if let t = decodeQQTrack(info, fallbackIndex: songBegin + idx), seenSongIDs.insert(t.id).inserted {
                    tracks.append(t)
                    added += 1
                }
            }
            if added == 0 { break }
            songBegin += nextList.count
        }
        if singerName.isEmpty { singerName = "未知歌手" }
        var albums: [AlbumSummary] = []
        var seenAlbumMids: Set<String> = []
        func appendAlbums(from list: [[String: Any]]) -> Int {
            var added = 0
            for a in list {
                let amid = (a["albumMid"] as? String ?? a["mid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !amid.isEmpty, seenAlbumMids.insert(amid).inserted else { continue }
                let rawDate = (a["publishDate"] as? String ?? a["pubTime"] as? String ?? a["publicTime"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let year = rawDate.count >= 4 && rawDate.prefix(4).allSatisfy(\.isNumber) ? String(rawDate.prefix(4)) : ""
                albums.append(AlbumSummary(
                    id: amid,
                    mid: amid,
                    name: a["albumName"] as? String ?? a["name"] as? String ?? "未知专辑",
                    artistName: singerName,
                    coverURL: "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(amid).jpg",
                    publishYear: year
                ))
                added += 1
            }
            return added
        }
        let firstAlbumData = (res?["albums"] as? [String: Any])?["data"] as? [String: Any]
        let firstAList = (firstAlbumData?["albumList"] as? [[String: Any]]) ?? []
        let totalAlbums = firstAlbumData?["total"].map(Self.intValue) ?? 0
        _ = appendAlbums(from: firstAList)
        var begin = firstAList.count
        var page = 1
        while !firstAList.isEmpty && page < 25 && (totalAlbums <= 0 || albums.count < totalAlbums) {
            let pageRes = await postMusicu([
                "comm": ["ct": 24, "cv": 0],
                "albums": [
                    "module": "music.musichallAlbum.AlbumListServer",
                    "method": "GetAlbumList",
                    "param": ["singerMid": smid, "order": 0, "number": 50, "begin": begin],
                ],
            ])
            let pList = (((pageRes?["albums"] as? [String: Any])?["data"] as? [String: Any])?["albumList"] as? [[String: Any]]) ?? []
            if pList.isEmpty { break }
            let added = appendAlbums(from: pList)
            if added == 0 { break }
            begin += pList.count
            page += 1
        }
        let summary = ArtistSummary(
            id: smid,
            mid: smid,
            name: singerName,
            coverURL: "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(smid).jpg"
        )
        return ArtistDetail(artist: summary, hotSongs: tracks, albums: albums, totalSongCount: max(totalSongs, tracks.count))
    }

    /// 分页拉取 QQ 音乐歌手热门歌曲（用于歌手页「查看全部」）。
    func fetchArtistSongs(singerMid: String, begin: Int, number: Int = 100) async -> (songs: [Track], hasMore: Bool) {
        let smid = singerMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !smid.isEmpty else { return ([], false) }
        let res = await postMusicu([
            "comm": ["ct": 24, "cv": 0],
            "songs": [
                "module": "musichall.song_list_server",
                "method": "GetSingerSongList",
                "param": ["singerMid": smid, "order": 1, "number": number, "begin": max(0, begin)],
            ],
        ])
        let data = (res?["songs"] as? [String: Any])?["data"] as? [String: Any]
        let sList = (data?["songList"] as? [[String: Any]]) ?? []
        let total = data?["totalNum"].map(Self.intValue) ?? 0
        var tracks: [Track] = []
        for (idx, item) in sList.enumerated() {
            guard let info = item["songInfo"] as? [String: Any] else { continue }
            if let t = decodeQQTrack(info, fallbackIndex: begin + idx) { tracks.append(t) }
        }
        // QQ 音乐 GetSingerSongList 单页上限通常为 30 首，不能用 sList.count >= number(100) 误判无更多。
        let hasMore = !sList.isEmpty && (total <= 0 ? sList.count >= 20 : begin + sList.count < total)
        return (tracks, hasMore)
    }

    func fetchCollections() async -> (albums: [AlbumSummary], artists: [ArtistSummary]) {
        guard isLoggedIn, !activeUin.isEmpty,
              let rec = records.first(where: { $0.uin == activeUin }) else { return ([], []) }
        let header = Self.buildCookieHeader(rec.cookies)
        let gtk = Self.calcGtk(rec.cookies)
        var albums: [AlbumSummary] = []
        var artists: [ArtistSummary] = []
        if activeUin.allSatisfy(\.isNumber) {
            let albUrl = "https://c.y.qq.com/fav/fcgi-bin/fcg_get_profile_order_asset.fcg?ct=20&cid=205360956&userid=\(activeUin)&reqtype=2&sin=0&ein=80&g_tk=\(gtk)&loginUin=\(activeUin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
            if let albRes = await Self.httpGetJSON(albUrl, cookieHeader: header, referer: "https://y.qq.com/portal/profile.html"),
               let data = albRes["data"] as? [String: Any],
               let list = data["albumlist"] as? [[String: Any]] {
                albums = list.compactMap { a -> AlbumSummary? in
                    let amid = (a["albummid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !amid.isEmpty else { return nil }
                    return AlbumSummary(
                        id: amid,
                        mid: amid,
                        name: a["albumname"] as? String ?? "未知专辑",
                        artistName: a["singername"] as? String ?? "",
                        coverURL: "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(amid).jpg"
                    )
                }
            }
            if let sgRes = await postMusicu([
                "comm": androidComm(),
                "req_0": [
                    "module": "music.concern.RelationList",
                    "method": "GetFollowSingerList",
                    "param": ["From": 0, "Size": 80, "HostUin": activeUin],
                ],
            ]),
               let req0 = sgRes["req_0"] as? [String: Any],
               let sData = req0["data"] as? [String: Any],
               let sList = (sData["List"] as? [[String: Any]]) ?? (sData["list"] as? [[String: Any]]) {
                artists = sList.compactMap { s -> ArtistSummary? in
                    let smid = (s["Mid"] as? String ?? s["mid"] as? String ?? s["singer_mid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !smid.isEmpty else { return nil }
                    let name = s["Name"] as? String ?? s["name"] as? String ?? s["nick"] as? String ?? "未知歌手"
                    let pic = Self.httpsURL(s["Avatar"] as? String ?? s["pic"] as? String ?? "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(smid).jpg")
                    return ArtistSummary(id: smid, mid: smid, name: name, coverURL: pic)
                }
            }
        }
        return (albums, artists)
    }

    func fetchComments(songID: Int, pagenum: Int = 0, pagesize: Int = 30, hotOnly: Bool = false) async -> SongCommentsPage {
        let header = effectiveCookieHeader
        let page = max(0, pagenum)
        let size = max(1, min(50, pagesize))
        let cmd = hotOnly ? 6 : 8
        let url = "https://c.y.qq.com/base/fcgi-bin/fcg_global_comment_h5.fcg?format=json&cid=205360772&reqtype=2&biztype=1&topid=\(songID)&cmd=\(cmd)&needmusiccrit=0&pagenum=\(page)&pagesize=\(size)"
        guard let root = await Self.httpGetJSON(url, cookieHeader: header, referer: "https://y.qq.com/") else {
            return SongCommentsPage()
        }
        func parse(_ list: [[String: Any]]?) -> [SongComment] {
            guard let list else { return [] }
            return list.enumerated().compactMap { idx, c in
                let raw = Self.unescapeHTML(c["rootcommentcontent"] as? String ?? "")
                    .replacingOccurrences(of: #"\[em\]e\d+\[/em\]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return nil }
                let cidStr = c["commentid"] as? String ?? "\(idx)"
                let cid = abs(cidStr.hashValue)
                let sec = c["time"] as? TimeInterval ?? 0
                let date = sec > 0 ? Date(timeIntervalSince1970: sec > 10_000_000_000 ? sec / 1000 : sec) : nil
                return SongComment(
                    id: cid,
                    nickname: c["nick"] as? String ?? "QQ音乐用户",
                    avatarURL: Self.httpsURL(c["avatarurl"] as? String ?? ""),
                    content: raw,
                    time: date,
                    likedCount: c["praisenum"] as? Int ?? 0
                )
            }
        }
        let comObj = root["comment"] as? [String: Any]
        let list = parse(comObj?["commentlist"] as? [[String: Any]])
        if hotOnly {
            let total = comObj?["commenttotal"] as? Int ?? list.count
            let more = !list.isEmpty && (page + 1) * size < total
            return SongCommentsPage(hot: list, latest: [], total: total, more: more)
        }
        let hot = page == 0 ? parse((root["hot_comment"] as? [String: Any])?["commentlist"] as? [[String: Any]]) : []
        let total = comObj?["commenttotal"] as? Int ?? list.count
        let more = !list.isEmpty && (page + 1) * size < total
        return SongCommentsPage(hot: hot, latest: list, total: total, more: more)
    }

    // MARK: - Cookie Parsing & Helpers

    static func parseCookieString(_ raw: String) -> [String: String] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("cookie:") {
            cleaned = String(cleaned.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        cleaned = cleaned.replacingOccurrences(of: "\r", with: ";")
            .replacingOccurrences(of: "\n", with: ";")

        var out: [String: String] = [:]
        for part in cleaned.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = part[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
            let v = part[part.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty, !v.isEmpty {
                out[k] = v
            }
        }
        return out
    }

    private static func extractIdentity(from dict: [String: String]) -> String {
        for key in identityKeys {
            let v = (dict[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty, v != "0", v.lowercased() != "o0" {
                return v
            }
        }
        return ""
    }

    private static func hasCredential(in dict: [String: String]) -> Bool {
        credentialKeys.contains { !(dict[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func extractUin(from dict: [String: String]) -> String {
        for key in identityKeys {
            let v = (dict[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !v.isEmpty, v != "0" else { continue }
            if key == "wxopenid" { return v }
            var s = v
            while s.first == "o" || s.first == "O" { s.removeFirst() }
            while s.first == "0" { s.removeFirst() }
            if !s.isEmpty { return s }
        }
        return ""
    }

    private static func defaultNickname(for uin: String) -> String {
        uin.isEmpty ? "QQ音乐用户" : "QQ音乐用户 \(uin)"
    }

    private static func buildCookieHeader(_ dict: [String: String]) -> String {
        dict.sorted { $0.key < $1.key }
            .filter { !$0.value.isEmpty }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    /// 优先当前激活的 QQ 账号，未激活时复用任意已保存的 QQ 账号 Cookie（供跨平台搜索/详情/播放使用）。
    private var effectiveCookieHeader: String {
        if isLoggedIn, !cookieHeader.isEmpty { return cookieHeader }
        if let saved = records.first(where: { !$0.cookies.isEmpty }) {
            let built = Self.buildCookieHeader(saved.cookies)
            if !built.isEmpty { return built }
        }
        return "uin=0; qqmusic_fromtag=66"
    }

    // MARK: - Profile & VIP Fetch & WeChat Helpers

    private struct ProfileResult: Sendable {
        let nickname: String
        let avatarURL: String
        let vipBadge: String
        init(nickname: String, avatarURL: String, vipBadge: String = "") {
            self.nickname = nickname
            self.avatarURL = avatarURL
            self.vipBadge = vipBadge
        }
    }

    private static func intValue(_ raw: Any?) -> Int {
        if let v = raw as? Int { return v }
        if let v = raw as? Int64 { return Int(truncatingIfNeeded: v) }
        if let v = raw as? NSNumber { return v.intValue }
        if let v = raw as? Double { return Int(v) }
        if let v = raw as? String { return Int(v.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }
        return 0
    }

    private static func nonZeroID(_ raw: Any?) -> String {
        let s = stringValue(raw)
        return (s.isEmpty || s == "0") ? "" : s
    }

    private static func firstNonEmpty(_ values: Any?...) -> String {
        for value in values {
            let s = stringValue(value)
            if !s.isEmpty { return s }
        }
        return ""
    }

    private static func usableNickname(_ raw: String?) -> String {
        guard let raw else { return "" }
        let nick = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nick.isEmpty else { return "" }
        let compact = nick.replacingOccurrences(of: " ", with: "")
        if compact.hasPrefix("QQ音乐用户") { return "" }
        return nick
    }

    private static func decodedPtNickname(_ cookies: [String: String]) -> String {
        let keys = cookies.keys.sorted().filter { $0 == "ptnick" || $0.hasPrefix("ptnick_") }
        for key in keys {
            guard let raw = cookies[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { continue }
            let text = raw.removingPercentEncoding ?? raw
            let bytes = Array(text.utf8)
            if bytes.count >= 2 && bytes.count.isMultiple(of: 2)
                && bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }) {
                let decodedBytes = stride(from: 0, to: bytes.count, by: 2).compactMap { idx -> UInt8? in
                    UInt8(String(decoding: bytes[idx...idx + 1], as: UTF8.self), radix: 16)
                }
                if decodedBytes.count == bytes.count / 2,
                   let utf8 = String(data: Data(decodedBytes), encoding: .utf8),
                   !utf8.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                    let clean = usableNickname(utf8)
                    if !clean.isEmpty { return clean }
                }
            }
            let clean = usableNickname(text)
            if !clean.isEmpty { return clean }
        }
        for key in ["nick", "nickname"] {
            if let raw = cookies[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                let clean = usableNickname(raw.removingPercentEncoding ?? raw)
                if !clean.isEmpty { return clean }
            }
        }
        return ""
    }

    private static func isWeChatCookies(_ cookies: [String: String]) -> Bool {
        let mlt = (cookies["music_login_type"] ?? cookies["tmeLoginType"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if mlt == "1" { return true }
        if mlt == "2" { return false }
        if (cookies["login_type"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == "2" { return true }
        return !(cookies["wxuin"] ?? "").isEmpty || !(cookies["wxopenid"] ?? "").isEmpty || !(cookies["wxskey"] ?? "").isEmpty
    }

    private static func loginType(from cookies: [String: String]) -> Int {
        let explicit = (cookies["music_login_type"] ?? cookies["tmeLoginType"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if explicit == "1" { return 1 }
        if explicit == "2" { return 2 }
        return isWeChatCookies(cookies) ? 1 : 2
    }

    private static func loginKey(from cookies: [String: String]) -> String {
        for k in ["musickey", "qm_keyst", "qqmusic_key", "music_key", "wxskey", "wx_skey", "p_skey", "skey"] {
            if let v = cookies[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                return v
            }
        }
        return ""
    }

    private static func encryptedUin(from cookies: [String: String]) -> String {
        for k in ["encryptUin", "euin", "encrypt_uin"] {
            if let v = cookies[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                return v
            }
        }
        return ""
    }

    private static func appCookieHeader(uin: String, cookies: [String: String]) -> String {
        let key = loginKey(from: cookies)
        let lt = loginType(from: cookies)
        var pairs: [String] = []
        if !uin.isEmpty && uin != "0" {
            pairs.append("uin=\(uin)")
            pairs.append("qqmusic_uin=\(uin)")
        }
        if !key.isEmpty {
            pairs.append("qm_keyst=\(key)")
            pairs.append("qqmusic_key=\(key)")
            pairs.append("musickey=\(key)")
        }
        pairs.append("tmeLoginType=\(lt)")
        if let wxuin = cookies["wxuin"], !wxuin.isEmpty { pairs.append("wxuin=\(wxuin)") }
        if let wxopenid = cookies["wxopenid"], !wxopenid.isEmpty { pairs.append("wxopenid=\(wxopenid)") }
        return pairs.joined(separator: "; ")
    }

    /// 微信登录态请求歌单/主页接口时不把 wxuin 塞进 uin，避免接口误把 64 位微信 ID 当成 QQ 号。
    private static func playlistCookieHeader(_ cookies: [String: String]) -> String {
        let excludeUin = isWeChatCookies(cookies) && !(cookies["wxuin"] ?? "").isEmpty
        return cookies.sorted { $0.key < $1.key }
            .filter { k, v in !v.isEmpty && !(excludeUin && k == "uin") }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    private static func extractPlaylistArray(from json: [String: Any]) -> [[String: Any]]? {
        for reqKey in ["req_1", "req_0", "req"] {
            if let req = json[reqKey] as? [String: Any],
               let data = req["data"] as? [String: Any] {
                for field in ["v_playlist", "playlist", "list", "v_list"] {
                    if let list = data[field] as? [[String: Any]], !list.isEmpty {
                        return list
                    }
                }
                if let body = data["body"] as? [String: Any], let list = body["v_playlist"] as? [[String: Any]], !list.isEmpty {
                    return list
                }
            }
        }
        return nil
    }

    private static func postMusicuRaw(_ body: [String: Any], cookieHeader: String, userAgent: String = apiUserAgent) async -> [String: Any]? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg"),
              let data = try? JSONSerialization.data(withJSONObject: body)
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        do {
            let (respData, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: respData) as? [String: Any]
        } catch {
            return nil
        }
    }

    private static func postAppMusicu(module: String, method: String, param: [String: Any], uin: String, cookies: [String: String]) async -> [String: Any]? {
        let key = loginKey(from: cookies)
        let lt = loginType(from: cookies)
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 14090008,
            "v": 14090008,
            "chid": "10003505",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "tmeLoginType": lt,
        ]
        if !uin.isEmpty && uin != "0" {
            comm["qq"] = uin
            comm["uin"] = uin
        }
        if !key.isEmpty {
            comm["authst"] = key
        }
        let payload: [String: Any] = [
            "comm": comm,
            "req_0": [
                "module": module,
                "method": method,
                "param": param,
            ],
        ]
        let ck = appCookieHeader(uin: uin, cookies: cookies)
        guard let root = await postMusicuRaw(payload, cookieHeader: ck, userAgent: "QQMusic 14090008(android 10)"),
              intValue(root["code"]) == 0,
              let req0 = root["req_0"] as? [String: Any],
              intValue(req0["code"]) == 0,
              let data = req0["data"] as? [String: Any]
        else { return nil }
        return data
    }

    private static func fetchProfile(uin: String, cookieHeader: String, cookies: [String: String], usesFallback: Bool = true) async -> ProfileResult {
        let fallbackNick = usesFallback ? (decodedPtNickname(cookies).isEmpty ? defaultNickname(for: uin) : decodedPtNickname(cookies)) : decodedPtNickname(cookies)
        let fallbackAvatar = httpsURL(cookies["logo"] ?? "")

        var resolvedNick = ""
        var resolvedAvatar = fallbackAvatar
        var resolvedVip = ""

        // 1. App 会话 UnifiedHomepageSrv.GetHomepageHeader（微信登录需传 encryptUin 或 str_musicid）
        let euin = encryptedUin(from: cookies)
        let headerTargets = [euin, uin]
            .filter { !$0.isEmpty && $0 != "0" }
            .reduce(into: [String]()) { out, val in
                if !out.contains(val) { out.append(val) }
            }
        for target in headerTargets {
            if let data = await postAppMusicu(
                module: "music.UnifiedHomepage.UnifiedHomepageSrv",
                method: "GetHomepageHeader",
                param: ["uin": target, "IsQueryTabDetail": 0],
                uin: uin,
                cookies: cookies
            ), let info = data["Info"] as? [String: Any], let base = info["BaseInfo"] as? [String: Any] {
                let candidateNick = usableNickname(firstNonEmpty(base["Name"], base["Nick"], base["Nickname"]))
                let candidateAvatar = httpsURL(firstNonEmpty(base["BigAvatar"], base["Avatar"], base["HeadPic"], base["Logo"]))
                if resolvedNick.isEmpty && !candidateNick.isEmpty { resolvedNick = candidateNick }
                if resolvedAvatar.isEmpty && !candidateAvatar.isEmpty { resolvedAvatar = candidateAvatar }
                if !resolvedNick.isEmpty && !resolvedAvatar.isEmpty { break }
            }
        }

        // 2. GetLoginUserInfo（App comm 与 Web comm 依次尝试）
        if resolvedNick.isEmpty || resolvedAvatar.isEmpty {
            let key = loginKey(from: cookies)
            let lt = loginType(from: cookies)
            let infoData: [String: Any]?
            if let appInfo = await postAppMusicu(
                module: "music.UserInfo.userInfoServer",
                method: "GetLoginUserInfo",
                param: [:],
                uin: uin,
                cookies: cookies
            ) {
                infoData = appInfo
            } else {
                var webComm: [String: Any] = ["ct": 24, "cv": 0, "uin": Int64(uin) ?? 0, "format": "json", "tmeLoginType": lt]
                if !uin.isEmpty && uin != "0" { webComm["qq"] = uin }
                if !key.isEmpty { webComm["authst"] = key }
                if let root = await postMusicuRaw([
                    "comm": webComm,
                    "req_0": ["module": "music.UserInfo.userInfoServer", "method": "GetLoginUserInfo", "param": [String: Any]()],
                ], cookieHeader: cookieHeader),
                   let req0 = root["req_0"] as? [String: Any],
                   intValue(req0["code"]) == 0 {
                    infoData = req0["data"] as? [String: Any]
                } else {
                    infoData = nil
                }
            }
            if let info = infoData?["info"] as? [String: Any] {
                let n = usableNickname(firstNonEmpty(info["nick"], info["nickname"]))
                let a = httpsURL(firstNonEmpty(info["logo"], info["headpic"], info["headurl"], info["avatar"], info["avatarUrl"], info["pic"]))
                if resolvedNick.isEmpty && !n.isEmpty { resolvedNick = n }
                if resolvedAvatar.isEmpty && !a.isEmpty { resolvedAvatar = a }
            }
        }

        // 3. Legacy fcg_get_profile_homepage（使用真实 gtk，兼容 userid=0 探测）
        if resolvedNick.isEmpty || resolvedAvatar.isEmpty {
            let gtk = calcGtk(cookies)
            let pCookie = playlistCookieHeader(cookies)
            let cookieCandidates = [pCookie, cookieHeader]
                .filter { !$0.isEmpty }
                .reduce(into: [String]()) { out, val in if !out.contains(val) { out.append(val) } }
            var homeURLs: [String] = []
            if !uin.isEmpty && uin.allSatisfy(\.isNumber) {
                homeURLs.append("https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid=\(uin)&reqfrom=1&g_tk=\(gtk)&loginUin=\(uin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0")
            }
            homeURLs.append("https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&ct=20&userid=0&reqfrom=1&reqtype=0&g_tk=\(gtk)&format=json")

            outer: for url in homeURLs {
                for ck in cookieCandidates {
                    if let root = await httpGetJSON(url, cookieHeader: ck, referer: "https://y.qq.com/"),
                       intValue(root["code"]) == 0,
                       let payload = root["data"] as? [String: Any],
                       let creator = payload["creator"] as? [String: Any] {
                        let n = usableNickname(firstNonEmpty(creator["nick"], creator["nickname"]))
                        let a = httpsURL(firstNonEmpty(creator["headpic"], creator["logo"], creator["headurl"]))
                        let v = parseVipBadge(from: creator)
                        if resolvedNick.isEmpty && !n.isEmpty { resolvedNick = n }
                        if resolvedAvatar.isEmpty && !a.isEmpty { resolvedAvatar = a }
                        if resolvedVip.isEmpty && !v.isEmpty { resolvedVip = v }
                        if !resolvedNick.isEmpty && !resolvedAvatar.isEmpty { break outer }
                    }
                }
            }
        }

        // 4. QQ 头像兜底（仅纯 QQ 号，微信登录不使用）
        if resolvedAvatar.isEmpty, !isWeChatCookies(cookies), !uin.isEmpty, uin.allSatisfy(\.isNumber) {
            resolvedAvatar = "https://q.qlogo.cn/headimg_dl?dst_uin=\(uin)&spec=640"
        }

        return ProfileResult(
            nickname: resolvedNick.isEmpty ? fallbackNick : resolvedNick,
            avatarURL: resolvedAvatar,
            vipBadge: resolvedVip
        )
    }

    private static func parseVipBadge(from creator: [String: Any]) -> String {
        guard let lvinfo = creator["lvinfo"] as? [[String: Any]] else { return "" }
        var best = ""
        var bestRank = 0
        for item in lvinfo {
            let url = (item["iconurl"] as? String ?? "").lowercased()
            if url.isEmpty || url.contains("grey") || url.contains("gray") || url.contains("off") { continue }
            let file = (url.split(separator: "/").last.map(String.init)) ?? url
            if let svipRange = file.range(of: #"svip[^0-9]*([1-9][0-9]*)"#, options: .regularExpression) {
                let matched = String(file[svipRange])
                let digits = matched.filter(\.isNumber)
                if let lv = Int(digits), 200 + lv > bestRank {
                    bestRank = 200 + lv
                    best = "SVIP\(lv)"
                }
                continue
            }
            if let vipRange = file.range(of: #"(?:^|[_-])[a-z]*vip[^0-9]*([1-9][0-9]*)"#, options: .regularExpression) {
                let matched = String(file[vipRange])
                let digits = matched.filter(\.isNumber)
                if let lv = Int(digits), 100 + lv > bestRank {
                    bestRank = 100 + lv
                    best = "VIP\(lv)"
                }
            }
        }
        return best
    }

    private static func fetchVipBadge(uin: String, cookieHeader: String, cookies: [String: String] = [:]) async -> String {
        let key = loginKey(from: cookies)
        let lt = loginType(from: cookies)

        // 1. VipLogin.VipLoginInter.vip_login_base（支持微信 tmeLoginType=1）
        if let appData = await postAppMusicu(
            module: "VipLogin.VipLoginInter",
            method: "vip_login_base",
            param: [:],
            uin: uin,
            cookies: cookies
        ), let identity = appData["identity"] as? [String: Any] {
            if intValue(identity["HugeVip"]) > 0 { return "超级会员" }
            if intValue(identity["LMFlag"]) > 0 || intValue(identity["svip"]) > 0 { return "豪华绿钻" }
            if intValue(identity["vip"]) > 0 { return "绿钻 VIP" }
        }

        var comm: [String: Any] = ["ct": 24, "cv": 0, "uin": Int64(uin) ?? 0, "format": "json", "tmeLoginType": lt]
        if !uin.isEmpty && uin != "0" { comm["qq"] = uin }
        if !key.isEmpty { comm["authst"] = key }
        let ck = appCookieHeader(uin: uin, cookies: cookies)
        if let vipRoot = await postMusicuRaw([
            "comm": comm,
            "req_0": [
                "module": "VipLogin.VipLoginInter",
                "method": "vip_login_base",
                "param": [String: Any](),
            ],
        ], cookieHeader: ck.isEmpty ? cookieHeader : ck),
           let req0 = vipRoot["req_0"] as? [String: Any],
           intValue(req0["code"]) == 0,
           let payload = req0["data"] as? [String: Any],
           let identity = payload["identity"] as? [String: Any] {
            if intValue(identity["HugeVip"]) > 0 { return "超级会员" }
            if intValue(identity["LMFlag"]) > 0 || intValue(identity["svip"]) > 0 { return "豪华绿钻" }
            if intValue(identity["vip"]) > 0 { return "绿钻 VIP" }
        }

        // 2. Fallback: music.member.getVipInfo.get_vip_info
        if let root = await postMusicuRaw([
            "comm": comm,
            "req_0": [
                "module": "music.member.getVipInfo",
                "method": "get_vip_info",
                "param": [String: Any](),
            ],
        ], cookieHeader: cookieHeader.isEmpty ? ck : cookieHeader),
           let req0 = root["req_0"] as? [String: Any],
           let payload = req0["data"] as? [String: Any] {
            if intValue(payload["super_vip"]) > 0 || intValue(payload["svip"]) > 0 {
                return "超级会员"
            }
            if intValue(payload["vip"]) > 0 || intValue(payload["green_vip"]) > 0 || intValue(payload["is_vip"]) > 0 {
                return "绿钻 VIP"
            }
            if let vipType = payload["vip_type"] as? String, !vipType.isEmpty, vipType != "0" {
                return "VIP"
            }
        }
        return ""
    }

    private func androidComm(uin: String, cookies: [String: String]) -> [String: Any] {
        let authst = Self.loginKey(from: cookies)
        let lt = Self.loginType(from: cookies)
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 14090008,
            "v": 14090008,
            "chid": "10003505",
            "tmeAppID": "qqmusic",
            "format": "json",
            "inCharset": "utf-8",
            "outCharset": "utf-8",
            "uin": uin.isEmpty ? "0" : uin,
            "tmeLoginType": lt,
        ]
        if !uin.isEmpty && uin != "0" { comm["qq"] = uin }
        if !authst.isEmpty { comm["authst"] = authst }
        return comm
    }

    private func androidComm() -> [String: Any] {
        let cookies = records.first(where: { $0.uin == activeUin })?.cookies ?? [:]
        return androidComm(uin: activeUin, cookies: cookies)
    }

    func createPlaylist(name: String) async throws -> (id: String, dirid: Int) {
        guard isLoggedIn else { throw AuthError.missingCredential(fromWeb: false) }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "请输入歌单名称"])
        }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlaylistBaseWrite",
                "method": "AddPlaylist",
                "param": ["dirName": trimmed],
            ],
        ]
        guard let res = await postMusicu(payload),
              let req0 = res["req_0"] as? [String: Any],
              (req0["code"] as? Int ?? -1) == 0,
              let data = req0["data"] as? [String: Any]
        else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐创建歌单失败"])
        }
        let dirid = data["dirId"] as? Int ?? 0
        let tid = Self.stringValue(data["tid"])
        await refreshLibrary()
        return (tid.isEmpty || tid == "0" ? String(dirid) : tid, dirid)
    }

    func deletePlaylist(dirid: Int) async throws {
        guard isLoggedIn, dirid > 0, dirid != 201 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法删除该歌单"])
        }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlaylistBaseWrite",
                "method": "DelPlaylist",
                "param": ["dirId": dirid],
            ],
        ]
        guard let res = await postMusicu(payload),
              let req0 = res["req_0"] as? [String: Any],
              (req0["code"] as? Int ?? -1) == 0
        else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐删除歌单失败"])
        }
        await refreshLibrary()
    }

    func updatePlaylistInfo(dirid: Int, name: String, desc: String) async throws {
        guard isLoggedIn, dirid > 0 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "歌单标识无效"])
        }
        var param: [String: Any] = ["dirId": dirid, "dirDesc": desc, "desc": desc, "mask": 95]
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { param["dirName"] = trimmed }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlaylistBaseWrite",
                "method": "EditPlaylist",
                "param": param,
            ],
        ]
        guard let res = await postMusicu(payload),
              let req0 = res["req_0"] as? [String: Any],
              (req0["code"] as? Int ?? -1) == 0
        else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐保存歌单信息失败"])
        }
        await refreshLibrary()
    }

    func resolveDirID(forPlaylistID playlistID: Int) -> Int {
        let idStr = String(playlistID)
        if let liked = likedPlaylist, (liked.id == idStr || liked.dirid == playlistID) {
            return liked.dirid > 0 ? liked.dirid : 201
        }
        if let hit = createdPlaylists.first(where: { $0.id == idStr || $0.dirid == playlistID }), hit.dirid > 0 {
            return hit.dirid
        }
        return playlistID == 201 ? 201 : 0
    }

    func invalidatePlaylistDetailCache(id: String) {
        playlistDetailMemoryCache.removeValue(forKey: id)
        try? FileManager.default.removeItem(at: accountPlaylistDirectory.appendingPathComponent("\(id).json"))
        try? FileManager.default.removeItem(at: Self.playlistCacheDir.appendingPathComponent("\(id).json"))
    }

    func removeCachedTrack(playlistID: String, trackID: Int) {
        if let existing = cachedPlaylistDetail(id: playlistID) {
            let filtered = existing.tracks.filter { $0.id != trackID }
            storePlaylistDetailCache(
                id: playlistID,
                detail: PlaylistDetail(tracks: filtered, playCount: existing.playCount, description: existing.description)
            )
        }
    }

    func updatePlaylistTracks(playlistID: Int, songIDs: [Int], adding: Bool) async throws {
        guard isLoggedIn else { throw AuthError.missingCredential(fromWeb: false) }
        let validSongs = songIDs.filter { $0 > 0 }
        guard !validSongs.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可操作的歌曲"])
        }
        var dirid = resolveDirID(forPlaylistID: playlistID)
        if dirid <= 0 {
            await refreshLibrary()
            dirid = resolveDirID(forPlaylistID: playlistID)
        }
        guard dirid > 0 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到该 QQ 音乐歌单目录编号"])
        }
        let tid: Int = {
            let idStr = String(playlistID)
            if let hit = createdPlaylists.first(where: { $0.id == idStr || $0.dirid == dirid }), let t = Int(hit.id) {
                return t
            }
            if let liked = likedPlaylist, (liked.id == idStr || dirid == 201), let t = Int(liked.id) {
                return t
            }
            return playlistID != dirid ? playlistID : 0
        }()
        let activeCookies = records.first(where: { $0.uin == activeUin })?.cookies ?? [:]
        try await writePlaylistSongs(
            dirid: dirid,
            tid: tid,
            songIDs: validSongs,
            adding: adding,
            uin: activeUin,
            cookies: activeCookies
        )
        let pidStr = tid > 0 ? String(tid) : String(playlistID)
        if adding {
            invalidatePlaylistDetailCache(id: pidStr)
            if String(playlistID) != pidStr { invalidatePlaylistDetailCache(id: String(playlistID)) }
        } else {
            for sid in validSongs {
                removeCachedTrack(playlistID: pidStr, trackID: sid)
                if String(playlistID) != pidStr { removeCachedTrack(playlistID: String(playlistID), trackID: sid) }
            }
        }
        if dirid == 201 {
            for sid in validSongs {
                if adding { likedTrackIDs.insert(sid) } else { likedTrackIDs.remove(sid) }
            }
        }
        Task { await self.refreshLibrary() }
    }

    static let likedLocalNotice = "由于官方收藏音乐没有封面和简介，但仍您可在以下用户名旁的箭头处修改封面和简介，您上传的封面和简介仅留存用作个人的歌单美化"

    private func localDescKey(playlistID: String) -> String {
        "antunes.qqmusic.localDesc.v1.\(activeUin.isEmpty ? "0" : activeUin).\(playlistID)"
    }

    func localPlaylistDescription(playlistID: String) -> String {
        defaults.string(forKey: localDescKey(playlistID: playlistID)) ?? ""
    }

    func saveLocalPlaylistDescription(playlistID: String, description: String) {
        defaults.set(description, forKey: localDescKey(playlistID: playlistID))
    }

    private static var customCoversDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AntunesQQCovers", isDirectory: true)
    }

    func defaultLikedPlaylistCoverURL() -> URL? {
        let dir = Self.customCoversDir
        let fileURL = dir.appendingPathComponent("qq-liked-default-v2.png")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("qq-liked-default-v1.png"))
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
            let text = Self.likedLocalNotice as NSString
            let insetX: CGFloat = 96
            let maxRect = CGSize(width: size.width - insetX * 2, height: size.height * 0.5)
            let bounds = text.boundingRect(
                with: maxRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs,
                context: nil
            )
            // Place slightly above vertical center so gradient title overlay at the bottom never covers it.
            let y = (size.height * 0.42) - (bounds.height / 2)
            let drawRect = CGRect(x: insetX, y: max(80, y), width: size.width - insetX * 2, height: ceil(bounds.height) + 8)
            text.draw(in: drawRect, withAttributes: attrs)
        }
        if let png = img.pngData() {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if (try? png.write(to: fileURL, options: .atomic)) != nil {
                return fileURL
            }
        }
        #endif
        return nil
    }

    func resolvePlaylistCoverURL(playlistID: String, remoteURL: String, isLiked: Bool = false) -> String {
        let dir = Self.customCoversDir
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) {
            let prefix = "\(playlistID)-"
            let legacy = "\(playlistID).jpg"
            let matched = files
                .filter { $0.lastPathComponent.hasPrefix(prefix) || $0.lastPathComponent == legacy }
                .sorted {
                    let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return d0 > d1
                }
            if let newest = matched.first {
                return newest.absoluteString
            }
        }
        if isLiked, let fallback = defaultLikedPlaylistCoverURL() {
            return fallback.absoluteString
        }
        return Self.httpsURL(remoteURL)
    }

    func saveCustomPlaylistCover(playlistID: String, imageData: Data) throws -> URL {
        let dir = Self.customCoversDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var finalData = imageData
        #if canImport(UIKit)
        if let img = UIImage(data: imageData), let jpeg = img.jpegData(compressionQuality: 0.9) {
            finalData = jpeg
        }
        #endif
        if let existing = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let prefix = "\(playlistID)-"
            let legacy = "\(playlistID).jpg"
            for f in existing where f.lastPathComponent.hasPrefix(prefix) || f.lastPathComponent == legacy {
                try? FileManager.default.removeItem(at: f)
            }
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let fileURL = dir.appendingPathComponent("\(playlistID)-\(stamp).jpg")
        try finalData.write(to: fileURL, options: .atomic)
        let urlStr = fileURL.absoluteString
        if let liked = likedPlaylist, liked.id == playlistID {
            likedPlaylist = PlaylistSummary(id: liked.id, name: liked.name, coverURL: urlStr, trackCount: liked.trackCount, isToplist: liked.isToplist, dirid: liked.dirid)
        }
        if let idx = createdPlaylists.firstIndex(where: { $0.id == playlistID }) {
            let old = createdPlaylists[idx]
            createdPlaylists[idx] = PlaylistSummary(id: old.id, name: old.name, coverURL: urlStr, trackCount: old.trackCount, isToplist: old.isToplist, dirid: old.dirid)
        }
        storeCachedLibrary(for: activeUin)
        return fileURL
    }

    func modifyPlaylistSongs(dirid: Int, tid: Int64 = 0, songIDs: [Int], add: Bool) async throws {
        guard isLoggedIn, dirid > 0, !songIDs.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "歌单或歌曲无效"])
        }
        let validSongs = songIDs.filter { $0 > 0 }
        guard !validSongs.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可操作的歌曲"])
        }
        let activeCookies = records.first(where: { $0.uin == activeUin })?.cookies ?? [:]
        try await writePlaylistSongs(
            dirid: dirid,
            tid: Int(tid),
            songIDs: validSongs,
            adding: add,
            uin: activeUin,
            cookies: activeCookies
        )
        if dirid == 201 {
            for sid in validSongs {
                if add { likedTrackIDs.insert(sid) } else { likedTrackIDs.remove(sid) }
            }
        }
    }

    private func writePlaylistSongs(dirid: Int,
                                    tid: Int,
                                    songIDs: [Int],
                                    adding: Bool,
                                    uin: String,
                                    cookies: [String: String]) async throws {
        let vSongInfo = songIDs.map { ["songId": $0, "songType": 0] }
        let param: [String: Any] = [
            "dirId": dirid,
            "tid": tid,
            "bFmtUtf8": true,
            "v_songInfo": vSongInfo,
        ]
        let payload: [String: Any] = [
            "comm": androidComm(uin: uin, cookies: cookies),
            "req_0": [
                "module": "music.musicasset.PlaylistDetailWrite",
                "method": adding ? "AddSonglist" : "DelSonglist",
                "param": param,
            ],
        ]
        let appCookie = Self.appCookieHeader(uin: uin, cookies: cookies)
        let webCookie = Self.buildCookieHeader(cookies)
        let attempts: [(cookie: String?, ua: String)] = [
            (appCookie.isEmpty ? nil : appCookie, "QQMusic 14090008(android 10)"),
            (webCookie.isEmpty ? nil : webCookie, Self.apiUserAgent),
        ]
        var lastMessage: String?
        for attempt in attempts {
            let root: [String: Any]?
            if let ck = attempt.cookie {
                root = await Self.postMusicuRaw(payload, cookieHeader: ck, userAgent: attempt.ua)
            } else {
                root = await postMusicu(payload)
            }
            guard let root, let req0 = root["req_0"] as? [String: Any] else { continue }
            let reqCode = req0["code"].map(Self.intValue) ?? -1
            let data = req0["data"] as? [String: Any]
            let retCode = data.map { Self.intValue($0["retCode"]) } ?? 0
            if reqCode == 0 && retCode == 0 {
                return
            }
            let msg = [
                data?["msg"] as? String,
                data?["errMsg"] as? String,
                req0["msg"] as? String,
            ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            if let msg { lastMessage = msg }
        }
        let fallback = adding ? "添加到 QQ 音乐歌单失败" : "从 QQ 音乐歌单移除失败"
        throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: lastMessage ?? fallback])
    }

    /// 同步 QQ 音乐自建歌单内歌曲顺序到官方服务器。
    func reorderPlaylistTracks(dirid: Int, tid: String, songIDs: [Int]) async throws {
        guard isLoggedIn, !activeUin.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "请先登录 QQ 音乐"])
        }
        let validSongs = songIDs.filter { $0 > 0 }
        guard !validSongs.isEmpty else { return }
        var resolvedDirId = dirid
        if resolvedDirId <= 0 {
            if let liked = likedPlaylist, liked.id == tid {
                resolvedDirId = liked.dirid > 0 ? liked.dirid : 201
            } else if let created = createdPlaylists.first(where: { $0.id == tid }), created.dirid > 0 {
                resolvedDirId = created.dirid
            }
        }
        guard resolvedDirId > 0 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未获取到有效的歌单 dirId，请先刷新歌单后重试"])
        }
        let tidInt = Int(tid) ?? 0
        let activeCookies = records.first(where: { $0.uin == activeUin })?.cookies ?? [:]
        let vSongInfo = validSongs.map { ["songId": $0, "songType": 0] }
        let vSongPair = validSongs.enumerated().map { ["songId": $0.element, "songType": 0, "order": $0.offset + 1] }
        let appCookie = Self.appCookieHeader(uin: activeUin, cookies: activeCookies)
        let webCookie = Self.buildCookieHeader(activeCookies)
        let attempts: [(cookie: String?, ua: String)] = [
            (appCookie.isEmpty ? nil : appCookie, "QQMusic 14090008(android 10)"),
            (webCookie.isEmpty ? nil : webCookie, Self.apiUserAgent),
        ]
        let variants: [(method: String, param: [String: Any])] = [
            ("SeqSonglist", [
                "dirId": resolvedDirId,
                "tid": tidInt == resolvedDirId ? 0 : tidInt,
                "bFmtUtf8": true,
                "v_songInfo": vSongInfo,
            ]),
            ("SeqSonglist", [
                "dirId": resolvedDirId,
                "tid": tidInt == resolvedDirId ? 0 : tidInt,
                "bFmtUtf8": true,
                "v_songPair": vSongPair,
            ]),
            ("OrderSonglist", [
                "dirId": resolvedDirId,
                "tid": tidInt == resolvedDirId ? 0 : tidInt,
                "bFmtUtf8": true,
                "v_songInfo": vSongInfo,
            ]),
        ]
        var lastMessage: String?
        var lastCodes: String?
        for variant in variants {
            let payload: [String: Any] = [
                "comm": androidComm(uin: activeUin, cookies: activeCookies),
                "req_0": [
                    "module": "music.musicasset.PlaylistDetailWrite",
                    "method": variant.method,
                    "param": variant.param,
                ],
            ]
            for attempt in attempts {
                let root: [String: Any]?
                if let ck = attempt.cookie {
                    root = await Self.postMusicuRaw(payload, cookieHeader: ck, userAgent: attempt.ua)
                } else {
                    root = await postMusicu(payload)
                }
                guard let root, let req0 = root["req_0"] as? [String: Any] else { continue }
                let reqCode = req0["code"].map(Self.intValue) ?? -1
                let data = req0["data"] as? [String: Any]
                let retCode = data.map { Self.intValue($0["retCode"]) } ?? 0
                if reqCode == 0 && retCode == 0 {
                    return
                }
                lastCodes = "\(variant.method) code=\(reqCode), ret=\(retCode), dirId=\(resolvedDirId)"
                let msg = [
                    data?["msg"] as? String,
                    data?["errMsg"] as? String,
                    req0["msg"] as? String,
                ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                if let msg { lastMessage = msg }
            }
        }
        let detail = lastMessage ?? (lastCodes.map { "QQ 音乐接口拒绝（\($0)）" } ?? "QQ 音乐歌单排序同步失败")
        throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: detail])
    }

    /// Writes to another saved QQ account's playlist without switching the active session.
    func updateOtherAccountPlaylistTracks(uin: String,
                                          credentials: [String: String],
                                          dirid: Int,
                                          tid: Int,
                                          songIDs: [Int],
                                          adding: Bool) async throws {
        let validSongs = songIDs.filter { $0 > 0 }
        guard !validSongs.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到可操作的歌曲"])
        }
        guard dirid > 0 || tid > 0 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到该 QQ 音乐歌单目录编号"])
        }
        let resolvedUin = uin.isEmpty ? Self.extractUin(from: credentials) : uin
        var resolvedDirID = dirid
        if resolvedDirID <= 0, tid > 0 {
            let tidStr = String(tid)
            if let base = await Self.postAppMusicu(
                module: "music.musicasset.PlaylistBaseRead",
                method: "GetPlaylistByUin",
                param: ["uin": resolvedUin],
                uin: resolvedUin,
                cookies: credentials
            ), let rawRows = base["v_playlist"] as? [[String: Any]] {
                let rows = Self.playlistRows(from: rawRows)
                if let match = rows.first(where: { $0.id == tidStr && $0.dirid > 0 }) {
                    resolvedDirID = match.dirid
                }
            }
            if resolvedDirID <= 0 {
                let rows = await createdPlaylists(credentials: credentials, uin: resolvedUin)
                if let match = rows.first(where: { $0.id == tidStr && $0.dirid > 0 }) {
                    resolvedDirID = match.dirid
                }
            }
        }
        guard resolvedDirID > 0 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "未找到该 QQ 音乐歌单目录编号"])
        }
        try await writePlaylistSongs(
            dirid: resolvedDirID,
            tid: tid == resolvedDirID ? 0 : tid,
            songIDs: validSongs,
            adding: adding,
            uin: resolvedUin,
            cookies: credentials
        )
    }

    func toggleLike(trackID: Int) async throws {
        let willLike = !likedTrackIDs.contains(trackID)
        try await modifyPlaylistSongs(dirid: 201, tid: 0, songIDs: [trackID], add: willLike)
    }

    func subscribePlaylist(dissid: String, subscribe: Bool) async throws {
        guard isLoggedIn, let tid = Int64(dissid.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "歌单编号无效"])
        }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.musicasset.PlaylistFavWrite",
                "method": subscribe ? "FavPlaylist" : "CancelFavPlaylist",
                "param": ["v_tid": [tid]],
            ],
        ]
        guard let res = await postMusicu(payload),
              let req0 = res["req_0"] as? [String: Any],
              (req0["code"] as? Int ?? -1) == 0
        else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: subscribe ? "收藏歌单失败" : "取消收藏失败"])
        }
        await refreshLibrary()
    }

    func likeComment(songID: Int, commentID: String, like: Bool) async throws {
        guard isLoggedIn else { throw AuthError.missingCredential(fromWeb: false) }
        let payload: [String: Any] = [
            "comm": androidComm(),
            "req_0": [
                "module": "music.globalComment.CommentWriteServer",
                "method": "PraiseComment",
                "param": [
                    "BizType": 1,
                    "BizId": String(songID),
                    "CmId": commentID,
                    "OpType": like ? 1 : 2,
                ],
            ],
        ]
        guard let res = await postMusicu(payload),
              let req0 = res["req_0"] as? [String: Any],
              (req0["code"] as? Int ?? -1) == 0
        else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: like ? "评论点赞失败" : "取消点赞失败"])
        }
    }

    // MARK: - Keychain

    private static func saveRecordsToKeychain(_ list: [SavedRecord]) -> Bool {
        guard let data = try? JSONEncoder().encode(list) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: savedAccountsKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    private static func loadRecordsFromKeychain() -> [SavedRecord]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: savedAccountsKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode([SavedRecord].self, from: data)
        else { return nil }
        return decoded
    }

    private static func loadLegacyCookiesFromKeychain() -> [String: String]? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: legacyCookiesKeychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return nil }
        return decoded
    }

    private static func deleteLegacyCookiesFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: legacyCookiesKeychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Official QR Login (QQ ptlogin2 + WeChat qrconnect)

    func cancelQRLogin() {
        qrGeneration = UUID()
        qrSig = ""
        qrCookies = [:]
        qrHandshakeCookies = []
        wxUUID = ""
        wxScanned = false
    }

    func startQRLogin(channel: QRChannel) async throws -> Data {
        cancelQRLogin()
        let generation = qrGeneration
        switch channel {
        case .qq:
            return try await fetchQQQRCode(generation: generation)
        case .wechat:
            return try await fetchWeChatQRCode(generation: generation)
        }
    }

    func pollQRLogin(channel: QRChannel) async throws -> QRScanState {
        let generation = qrGeneration
        switch channel {
        case .qq:
            return try await pollQQQR(generation: generation)
        case .wechat:
            return try await pollWeChatQR(generation: generation)
        }
    }

    private func checkQRGeneration(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard generation == qrGeneration else { throw CancellationError() }
    }

    private func fetchQQQRCode(generation: UUID) async throws -> Data {
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrshow")!
        comps.queryItems = [
            URLQueryItem(name: "appid", value: "716027609"),
            URLQueryItem(name: "e", value: "2"),
            URLQueryItem(name: "l", value: "M"),
            URLQueryItem(name: "s", value: "3"),
            URLQueryItem(name: "d", value: "72"),
            URLQueryItem(name: "v", value: "4"),
            URLQueryItem(name: "t", value: String(format: "%.6f", Double.random(in: 0...1))),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await qrURLSession.data(for: request)
        try checkQRGeneration(generation)
        collectQRCookies(from: response)
        guard let sig = qrCookies["qrsig"], !sig.isEmpty, !data.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "获取 QQ 二维码失败，请检查网络后重试"])
        }
        qrSig = sig
        return data
    }

    private func pollQQQR(generation: UUID) async throws -> QRScanState {
        guard !qrSig.isEmpty else { return .expired }
        var comps = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        comps.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: "\(Self.hash33(qrSig))"),
            URLQueryItem(name: "ptredirect", value: "0"),
            URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(Int(Date().timeIntervalSince1970 * 1000))"),
            URLQueryItem(name: "js_ver", value: "22080914"),
            URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "login_sig", value: ""),
            URLQueryItem(name: "pt_uistyle", value: "40"),
            URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "o1vId", value: "49283d5cbb01a744d46314da4608d929"),
        ]
        var request = URLRequest(url: comps.url!)
        request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("qrsig=\(qrSig)", forHTTPHeaderField: "Cookie")
        let (data, response) = try await qrURLSession.data(for: request)
        try checkQRGeneration(generation)
        collectQRCookies(from: response)
        guard let text = String(data: data, encoding: .utf8),
              let parsed = Self.parsePTUI(text) else {
            return .error("QQ 登录接口异常，请重试")
        }
        switch parsed.code {
        case "0":
            guard let url = parsed.url else { return .error("登录成功但凭证获取失败") }
            do {
                let creds = try await completeQQOAuth(redirectURL: url, generation: generation)
                try checkQRGeneration(generation)
                try await completeLogin(rawCookies: creds, fromWeb: false)
                return .success
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .error(error.localizedDescription)
            }
        case "65", "68":
            return .expired
        case "67":
            return .scanned
        case "66":
            return .waiting
        default:
            return .waiting
        }
    }

    private func completeQQOAuth(redirectURL: String, generation: UUID) async throws -> [String: String] {
        try checkQRGeneration(generation)
        var current = redirectURL
        for _ in 0..<6 {
            try checkQRGeneration(generation)
            guard let url = URL(string: current), Self.isQQHostURL(url) else {
                throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 登录跳转地址无效，请重新扫码"])
            }
            var request = URLRequest(url: url)
            request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            request.setValue(qrHandshakeCookieHeader(for: url, includeQRSignature: url.path == "/check_sig"), forHTTPHeaderField: "Cookie")
            let (_, response) = try await qrURLSession.data(for: request)
            try checkQRGeneration(generation)
            collectQRCookies(from: response)
            guard let http = response as? HTTPURLResponse, http.statusCode < 400 else {
                throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 扫码已确认，但登录会话建立失败，请重新扫码"])
            }
            guard (300...399).contains(http.statusCode),
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: url)?.absoluteURL else { break }
            current = next.absoluteString
        }

        let authURL = URL(string: "https://graph.qq.com/oauth2.0/authorize")!
        let graphCookies = qrHandshakeCookies(for: authURL)
        let graphKey = graphCookies.first(where: { $0.name == "p_skey" })?.value
            ?? graphCookies.first(where: { $0.name == "skey" })?.value ?? ""
        guard !graphKey.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 扫码已确认，但未取得授权会话，请重新扫码"])
        }
        let fields: [String: String] = [
            "response_type": "code",
            "client_id": "100497308",
            "redirect_uri": "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/",
            "scope": "all", "state": "state", "switch": "", "from_ptlogin": "1",
            "src": "1", "update_auth": "1", "openapi": "80901010_1030",
            "g_tk": "\(Self.hash5381(graphKey))",
            "auth_time": "\(Int(Date().timeIntervalSince1970 * 1000))",
            "ui": "DFEC5395-9E69-4D3E-96A6-300BB770874D",
        ]
        var authRequest = URLRequest(url: authURL)
        authRequest.httpMethod = "POST"
        authRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        authRequest.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        authRequest.setValue("https://graph.qq.com/", forHTTPHeaderField: "Referer")
        authRequest.setValue(qrHandshakeCookieHeader(for: authURL), forHTTPHeaderField: "Cookie")
        authRequest.httpBody = Self.qrFormEncode(fields).data(using: .utf8)
        let (_, authResponse) = try await qrURLSession.data(for: authRequest)
        try checkQRGeneration(generation)
        collectQRCookies(from: authResponse)
        guard let http = authResponse as? HTTPURLResponse,
              (300...399).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              let callback = URL(string: location, relativeTo: authURL)?.absoluteURL,
              Self.isQQHostURL(callback),
              let code = Self.extractOAuthCode(from: callback.absoluteString), !code.isEmpty else {
            let status = (authResponse as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 授权未返回凭证（HTTP \(status)），请重新扫码"])
        }

        let loginURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        let body: [String: Any] = [
            "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0],
            "req": ["module": "QQConnectLogin.LoginServer", "method": "QQLogin", "param": ["code": code]],
        ]
        var loginRequest = URLRequest(url: loginURL)
        loginRequest.httpMethod = "POST"
        loginRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        loginRequest.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        loginRequest.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        loginRequest.setValue(qrHandshakeCookieHeader(for: loginURL), forHTTPHeaderField: "Cookie")
        loginRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (loginData, loginResponse) = try await qrURLSession.data(for: loginRequest)
        try checkQRGeneration(generation)
        guard let loginHTTP = loginResponse as? HTTPURLResponse, (200..<300).contains(loginHTTP.statusCode) else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 授权已完成，但 QQ 音乐登录失败，请重试"])
        }
        let json = (try? JSONSerialization.jsonObject(with: loginData)) as? [String: Any]
        let req = json?["req"] as? [String: Any]
        if let ret = json?["code"] as? Int, ret != 0 {
            throw NSError(domain: "QQMusicAuth", code: ret, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐拒绝登录（\(ret)），请重新扫码"])
        }
        if let ret = req?["code"] as? Int, ret != 0 {
            throw NSError(domain: "QQMusicAuth", code: ret, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐凭证换取失败（\(ret)），请重新扫码"])
        }
        collectQRCookies(from: loginResponse)
        var merged = qrCookies
        if let data = req?["data"] as? [String: Any] {
            Self.mergeLoginData(data, into: &merged, defaultLoginType: 2)
        }
        return merged
    }

    private func fetchWeChatQRCode(generation: UUID) async throws -> Data {
        let appID = "wx48db31d50e334801"
        let entry = "https://open.weixin.qq.com/connect/qrconnect"
        var comps = URLComponents(string: entry)!
        comps.queryItems = [
            URLQueryItem(name: "appid", value: appID),
            URLQueryItem(name: "redirect_uri", value: "https://y.qq.com/portal/wx_redirect.html?login_type=2&surl=https://y.qq.com/"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "snsapi_login"),
            URLQueryItem(name: "state", value: "STATE"),
            URLQueryItem(name: "href", value: "https://y.qq.com/mediastyle/music_v17/src/css/popup_wechat.css#wechat_redirect"),
        ]
        var pageReq = URLRequest(url: comps.url!)
        pageReq.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        let (pageData, pageResp) = try await qrURLSession.data(for: pageReq)
        try checkQRGeneration(generation)
        guard (pageResp as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "获取微信二维码失败，请检查网络后重试"])
        }
        let html = String(decoding: pageData, as: UTF8.self)
        guard let uuid = Self.regexCaptures(#"uuid=([A-Za-z0-9_-]+)""#, in: html).first, !uuid.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "微信二维码参数解析失败，请重试"])
        }
        let imgURL = URL(string: "https://open.weixin.qq.com/connect/qrcode/\(uuid)")!
        var imgReq = URLRequest(url: imgURL)
        imgReq.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        imgReq.setValue(entry, forHTTPHeaderField: "Referer")
        let (imgData, imgResp) = try await qrURLSession.data(for: imgReq)
        try checkQRGeneration(generation)
        guard (imgResp as? HTTPURLResponse)?.statusCode == 200, !imgData.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "微信二维码图片加载失败，请重试"])
        }
        wxUUID = uuid
        wxScanned = false
        return imgData
    }

    private func pollWeChatQR(generation: UUID) async throws -> QRScanState {
        guard !wxUUID.isEmpty else { return .expired }
        var poll = URLComponents(string: "https://lp.open.weixin.qq.com/connect/l/qrconnect")!
        poll.queryItems = [
            URLQueryItem(name: "uuid", value: wxUUID),
            URLQueryItem(name: "_", value: "\(Int(Date().timeIntervalSince1970 * 1000))"),
        ]
        if wxScanned {
            poll.queryItems?.append(URLQueryItem(name: "last", value: "404"))
        }
        var request = URLRequest(url: poll.url!, timeoutInterval: 25)
        request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://open.weixin.qq.com/", forHTTPHeaderField: "Referer")
        let data: Data
        do {
            let (respData, resp) = try await qrURLSession.data(for: request)
            try checkQRGeneration(generation)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return .waiting }
            data = respData
        } catch let err as URLError where err.code == .timedOut {
            return wxScanned ? .scanned : .waiting
        }
        let text = String(decoding: data, as: UTF8.self)
        let fields = Self.regexCaptures(#"window\.wx_errcode\s*=\s*(\d+);\s*window\.wx_code\s*=\s*'([^']*)'"#, in: text)
        guard fields.count == 2 else { return .waiting }
        switch fields[0] {
        case "408":
            return wxScanned ? .scanned : .waiting
        case "404":
            wxScanned = true
            return .scanned
        case "405":
            let code = fields[1]
            guard !code.isEmpty else { return .error("微信授权码为空，请重新扫码") }
            do {
                let creds = try await exchangeWeChatCode(code, generation: generation)
                try checkQRGeneration(generation)
                try await completeLogin(rawCookies: creds, fromWeb: false)
                return .success
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .error(error.localizedDescription)
            }
        case "402":
            return .expired
        case "403":
            return .error("微信已取消登录")
        default:
            return .error("微信扫码失败（\(fields[0])）")
        }
    }

    private func exchangeWeChatCode(_ code: String, generation: UUID) async throws -> [String: String] {
        let loginURL = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!
        let body: [String: Any] = [
            "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0, "tmeLoginType": 1],
            "req": [
                "module": "music.login.LoginServer",
                "method": "Login",
                "param": ["code": code, "strAppid": "wx48db31d50e334801"],
            ],
        ]
        var request = URLRequest(url: loginURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await qrURLSession.data(for: request)
        try checkQRGeneration(generation)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "微信授权已完成，但 QQ 音乐登录失败，请重试"])
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let req = json?["req"] as? [String: Any]
        if let ret = json?["code"] as? Int, ret != 0 {
            throw NSError(domain: "QQMusicAuth", code: ret, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐拒绝登录（\(ret)），请重新扫码"])
        }
        if let ret = req?["code"] as? Int, ret != 0 {
            throw NSError(domain: "QQMusicAuth", code: ret, userInfo: [NSLocalizedDescriptionKey: "微信凭证换取失败（\(ret)），请重新扫码"])
        }
        var merged: [String: String] = [:]
        if let payload = req?["data"] as? [String: Any] {
            Self.mergeLoginData(payload, into: &merged, defaultLoginType: 1)
        }
        return merged
    }

    // MARK: - SMS Login (QIMEI + Android musicu LoginServer)

    private static let qimeiRsaDerB64 = "MIGJAoGBAMQjGDCi61/CgnFwZB552A/sUb2poi5LSrN9HyBaSuRNkozaJYefZqNCkFFmMxKhJ/r4oka9qvY5GEF+kNfJW1kIqmotD4UuSmdwKUpUisHC/o8fJS+4JvSshquaAOfOR9ACpW58S1HriJrMYMpq28n3LoH00xsd10ZIBSZFMKsdAgMBAAE="
    private static let androidAppUA = "QQMusic 14090008(android 10)"
    private static let collectionDeviceKey = "antunes.qqmusic.collectionDevice.v1"
    private static let expiredRpcCodes: Set<Int> = [1000, 4000, 104400, 104401]
    private static let phoneProblems: [Int: String] = [
        20271: "验证码错误",
        20261: "登录参数错误",
        20277: "账号受限，请到 QQ 音乐 App 处理",
        20278: "账号受限，请到 QQ 音乐 App 处理",
        20450: "账号受限，请到 QQ 音乐 App 处理",
        20279: "这个账号登录的设备数已到上限，请到 QQ 音乐 App 移除设备",
        100001: "验证码发送太频繁，请稍后再试",
        104604: "操作太频繁，请稍后再试",
    ]

    private struct CollectionDevice: Codable {
        var openID: String
        var androidID: String
        var fingerprint: String
        var imei: String
        var kernel: String
        var qimei: String?
        var qimei36: String?
        var qimeiExpiry: Int64?
        var uid: String?
        var sid: String?
    }

    private struct CollectionRPCError: Error {
        let isAuthExpired: Bool
        let code: Int
        let data: [String: Any]?
        let message: String
    }

    func sendSmsCode(phone: String) async throws -> URL? {
        let trimmed = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "请输入手机号码"])
        }
        do {
            _ = try await loginCall(
                method: "SendPhoneAuthCode",
                param: ["tmeAppid": "qqmusic", "areaCode": "86", "phoneNo": trimmed],
                commOverrides: ["tmeLoginMethod": 3]
            )
            return nil
        } catch let err as CollectionRPCError {
            if err.code == 20276, let data = err.data {
                let raw = (data["securityURL"] as? String) ?? (data["securityUrl"] as? String) ?? ""
                if let url = Self.validatedSecurityURL(raw) {
                    return url
                }
            }
            throw Self.mappedPhoneError(err)
        }
    }

    func loginBySms(phone: String, code: String) async throws {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty, !trimmedCode.isEmpty else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "请输入手机号和验证码"])
        }
        let data: [String: Any]
        do {
            data = try await loginCall(
                method: "Login",
                param: ["phoneNo": trimmedPhone, "code": trimmedCode, "loginMode": 1],
                commOverrides: ["tmeLoginMethod": 3, "tmeLoginType": 0]
            )
        } catch let err as CollectionRPCError {
            throw Self.mappedPhoneError(err)
        }
        var merged: [String: String] = [:]
        Self.mergeLoginData(data, into: &merged, defaultLoginType: 2)
        try await completeLogin(rawCookies: merged, fromWeb: false)
    }

    private static func mappedPhoneError(_ err: CollectionRPCError) -> NSError {
        if err.isAuthExpired {
            return NSError(domain: "QQMusicAuth", code: err.code, userInfo: [
                NSLocalizedDescriptionKey: "QQ 音乐拒绝了这次请求，请核对手机号和验证码（\(err.code)）"
            ])
        }
        if err.code == 20276 {
            return NSError(domain: "QQMusicAuth", code: err.code, userInfo: [
                NSLocalizedDescriptionKey: "QQ 音乐的安全验证没有通过，请重试或改用其他登录方式（20276）"
            ])
        }
        if err.code != 0 {
            let prefix = phoneProblems[err.code] ?? "QQ 音乐手机号登录失败"
            return NSError(domain: "QQMusicAuth", code: err.code, userInfo: [
                NSLocalizedDescriptionKey: "\(prefix)（\(err.code)）"
            ])
        }
        return NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: err.message])
    }

    private static func validatedSecurityURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == "qq.com" || host.hasSuffix(".qq.com")
                || host == "tencentmusic.com" || host.hasSuffix(".tencentmusic.com") else {
            return nil
        }
        return url
    }

    private func loadCollectionDevice() -> CollectionDevice {
        if let raw = defaults.data(forKey: Self.collectionDeviceKey),
           let decoded = try? JSONDecoder().decode(CollectionDevice.self, from: raw),
           !decoded.openID.isEmpty {
            return decoded
        }
        var digits = (0..<14).map { _ in Int.random(in: 0...9) }
        var sum = 0
        for i in 0..<14 {
            let v = (i % 2 == 0) ? digits[i] : (digits[i] * 2)
            sum += v > 9 ? (v - 9) : v
        }
        digits.append((10 - (sum % 10)) % 10)
        let dev = CollectionDevice(
            openID: Self.randomHex(32),
            androidID: Self.randomHex(16),
            fingerprint: "xiaomi/iarim/sagit:10/eomam.200122.001/\(Int.random(in: 1_000_000...9_999_999)):user/release-keys",
            imei: digits.map(String.init).joined(),
            kernel: "Linux 5.4.0-54-generic-\(Self.randomHex(8)) (android-build@google.com)"
        )
        saveCollectionDevice(dev)
        return dev
    }

    private func saveCollectionDevice(_ dev: CollectionDevice) {
        if let encoded = try? JSONEncoder().encode(dev) {
            defaults.set(encoded, forKey: Self.collectionDeviceKey)
        }
    }

    private func readyCollectionDevice() async throws -> CollectionDevice {
        var dev = loadCollectionDevice()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if dev.qimei == nil || dev.qimei?.isEmpty == true || (dev.qimeiExpiry ?? 0) <= nowMs {
            try await fetchQIMEI(&dev, dateMs: nowMs, retryOnSkew: true)
        }
        if dev.sid == nil || dev.sid?.isEmpty == true {
            let data = try await collectionRPC(
                dev: dev,
                module: "music.getSession.session",
                method: "GetSession",
                param: ["uid": dev.uid ?? "", "vkey": 0, "caller": 0]
            )
            let session = data["session"] as? [String: Any]
            let uid = (session?["uid"] as? String) ?? (session?["uid"] as? NSNumber)?.stringValue ?? ""
            let sid = (session?["sid"] as? String) ?? (session?["sid"] as? NSNumber)?.stringValue ?? ""
            guard !uid.isEmpty, !sid.isEmpty else {
                throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐设备会话初始化失败"])
            }
            dev.uid = uid
            dev.sid = sid
            saveCollectionDevice(dev)
        }
        return dev
    }

    private func fetchQIMEI(_ dev: inout CollectionDevice, dateMs: Int64, retryOnSkew: Bool) async throws {
        let ts = dateMs / 1000
        let appKey = "0AND0HD6FE4HY80F"
        let key = Self.randomHex(16)
        let nonce = Self.randomHex(16)
        let extra = "{\"appKey\":\"\(appKey)\"}"
        let date = Date(timeIntervalSince1970: TimeInterval(dateMs) / 1000.0)
        let monthFmt = DateFormatter()
        monthFmt.locale = Locale(identifier: "en_US_POSIX")
        monthFmt.timeZone = TimeZone(secondsFromGMT: 0)
        monthFmt.dateFormat = "yyyy-MM"
        let month = monthFmt.string(from: date)
        let beaconDate = "\(month)-01\(Int.random(in: 100000...999999)).\(Int.random(in: 100000000...999999999))"
        let datedIndices: Set<Int> = [1, 2, 13, 14, 17, 18, 21, 22, 25, 26, 29, 30, 33, 34, 37, 38]
        var beacon = ""
        for i in 1...40 {
            let val: String
            if i == 3 {
                val = "0000000000000000"
            } else if i == 4 {
                val = Self.randomHex(16).replacingOccurrences(of: "0", with: "1")
            } else if datedIndices.contains(i) {
                val = beaconDate
            } else {
                val = "\(Int.random(in: 0...9999))"
            }
            beacon += "k\(i):\(val);"
        }
        let uptimeFmt = DateFormatter()
        uptimeFmt.locale = Locale(identifier: "en_US_POSIX")
        uptimeFmt.timeZone = TimeZone(secondsFromGMT: 0)
        uptimeFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let uptimeDate = Date(timeIntervalSince1970: TimeInterval(dateMs) / 1000.0 - TimeInterval(Int.random(in: 0...14400)))
        let uptime = uptimeFmt.string(from: uptimeDate)
        let reservedObj: [String: Any] = [
            "harmony": "0",
            "clone": "0",
            "containe": "",
            "oz": "UhYmelwouA+V2nPWbOvLTgN2/m8jwGB+yUB5v9tysQg=",
            "oo": "Xecjt+9S1+f8Pz2VLSxgpw==",
            "kelong": "0",
            "uptimes": uptime,
            "multiUser": "0",
            "bod": "Xiaomi",
            "dv": "sagit",
            "firstLevel": "",
            "manufact": "Xiaomi",
            "name": "MI 6",
            "host": "se.infra",
            "kernel": dev.kernel,
        ]
        let reservedData = try JSONSerialization.data(withJSONObject: reservedObj)
        let reservedStr = String(decoding: reservedData, as: UTF8.self)
        let payloadObj: [String: Any] = [
            "androidId": dev.androidID,
            "platformId": 1,
            "appKey": appKey,
            "appVersion": "14.9.0.8",
            "beaconIdSrc": beacon,
            "brand": "Xiaomi",
            "channelId": "10003505",
            "cid": "",
            "imei": dev.imei,
            "imsi": "",
            "mac": "",
            "model": "MI 6",
            "networkType": "unknown",
            "oaid": "",
            "osVersion": "Android 10,level 29",
            "qimei": "",
            "qimei36": "",
            "sdkVersion": "1.2.13.6",
            "targetSdkVersion": "33",
            "audit": "",
            "userId": "{}",
            "packageId": "com.tencent.qqmusic",
            "deviceType": "Phone",
            "sdkName": "",
            "reserved": reservedStr,
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj)
        guard let wrappedKey = Self.rsaEncryptPKCS1Base64(Data(key.utf8), derBase64: Self.qimeiRsaDerB64),
              let params = Self.aes128CBCEncryptBase64(payloadData, key: key, iv: key) else {
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐设备验证加密失败"])
        }
        let bodyObj: [String: Any] = [
            "app": 0,
            "os": 1,
            "qimeiParams": [
                "key": wrappedKey,
                "params": params,
                "time": "\(ts)",
                "nonce": nonce,
                "sign": Data((wrappedKey + params + "\(ts * 1000)" + nonce + "ZdJqM15EeO2zWc08" + extra).utf8).md5Hex(),
                "extra": extra,
            ],
        ]
        var req = URLRequest(url: URL(string: "https://api.tencentmusic.com/tme/trpc/proxy")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("GetQimei", forHTTPHeaderField: "method")
        req.setValue("trpc.tme_datasvr.qimeiproxy.QimeiProxy", forHTTPHeaderField: "service")
        req.setValue("qimei_qq_android", forHTTPHeaderField: "appid")
        req.setValue(Data(("qimei_qq_androidpzAuCmaFAaFaHrdakPjLIEqKrGnSOOvH\(ts)").utf8).md5Hex(), forHTTPHeaderField: "sign")
        req.setValue("QQMusic", forHTTPHeaderField: "User-Agent")
        req.setValue("\(ts)", forHTTPHeaderField: "timestamp")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (respData, response) = try await qrURLSession.data(for: req)
        let http = response as? HTTPURLResponse
        let outer = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
        var inner: [String: Any]?
        if let strData = outer?["data"] as? String, let raw = strData.data(using: .utf8) {
            inner = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
        } else {
            inner = outer?["data"] as? [String: Any]
        }
        let data = inner?["data"] as? [String: Any]
        let q16 = (data?["q16"] as? String) ?? ""
        let q36 = (data?["q36"] as? String) ?? ""
        if http?.statusCode != 200 || q16.isEmpty || q36.isEmpty {
            if retryOnSkew, let dateHeader = http?.value(forHTTPHeaderField: "Date"),
               let serverDate = Self.parseHTTPDate(dateHeader) {
                let serverMs = Int64(serverDate.timeIntervalSince1970 * 1000)
                if abs(serverMs - dateMs) > 300_000 {
                    try await fetchQIMEI(&dev, dateMs: serverMs, retryOnSkew: false)
                    return
                }
            }
            throw NSError(domain: "QQMusicAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐设备验证失败"])
        }
        dev.qimei = q16
        dev.qimei36 = q36
        dev.qimeiExpiry = Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000
        saveCollectionDevice(dev)
    }

    private func loginCall(method: String, param: [String: Any], commOverrides: [String: Any]) async throws -> [String: Any] {
        let dev = try await readyCollectionDevice()
        return try await collectionRPC(
            dev: dev,
            module: "music.login.LoginServer",
            method: method,
            param: param,
            commOverrides: commOverrides
        )
    }

    private func collectionRPC(dev: CollectionDevice, module: String, method: String, param: [String: Any], commOverrides: [String: Any] = [:], cookieHeader: String? = nil) async throws -> [String: Any] {
        var comm: [String: Any] = [
            "ct": 11,
            "cv": 14090008,
            "v": 14090008,
            "chid": "10003505",
            "tmeAppID": "qqmusic",
            "QIMEI": dev.qimei ?? "",
            "QIMEI36": dev.qimei36 ?? "",
            "OpenUDID": dev.openID,
            "udid": dev.openID,
            "OpenUDID2": dev.openID,
            "aid": dev.androidID,
            "os_ver": "10",
            "phonetype": "MI 6",
            "devicelevel": "29",
            "newdevicelevel": "29",
            "rom": dev.fingerprint,
        ]
        if let uid = dev.uid, !uid.isEmpty { comm["uid"] = uid }
        if let sid = dev.sid, !sid.isEmpty { comm["sid"] = sid }
        for (k, v) in commOverrides { comm[k] = v }

        let bodyObj: [String: Any] = [
            "comm": comm,
            "req_0": [
                "module": module,
                "method": method,
                "param": param,
            ],
        ]
        var req = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.androidAppUA, forHTTPHeaderField: "User-Agent")
        if let cookieHeader, !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, response) = try await qrURLSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CollectionRPCError(isAuthExpired: false, code: code, data: nil, message: "网络异常 HTTP \(code)")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let block = json["req_0"] as? [String: Any],
              let topCode = json["code"] as? Int,
              let blockCode = block["code"] as? Int else {
            throw CollectionRPCError(isAuthExpired: false, code: -1, data: nil, message: "QQ 音乐返回了无法识别的数据")
        }
        let blockData = block["data"] as? [String: Any]
        for val in [topCode, blockCode, block["subcode"] as? Int].compactMap({ $0 }) {
            if Self.expiredRpcCodes.contains(val) {
                throw CollectionRPCError(isAuthExpired: true, code: val, data: blockData, message: "QQ 音乐登录已过期，请重新登录")
            }
            if val != 0 {
                throw CollectionRPCError(isAuthExpired: false, code: val, data: blockData, message: "QQ 音乐 \(method) 失败（\(val)）")
            }
        }
        guard let blockData else {
            throw CollectionRPCError(isAuthExpired: false, code: -1, data: nil, message: "QQ 音乐返回了空数据")
        }
        return blockData
    }

    private static func randomHex(_ count: Int) -> String {
        let chars = Array("0123456789abcdef")
        return String((0..<count).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    private static func parseHTTPDate(_ text: String) -> Date? {
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 0)
            fmt.dateFormat = format
            if let date = fmt.date(from: text) { return date }
        }
        return nil
    }

    private static func rsaEncryptPKCS1Base64(_ data: Data, derBase64: String) -> String? {
        guard let keyData = Data(base64Encoded: derBase64) else { return nil }
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(keyData as CFData, attrs as CFDictionary, nil),
              let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data as CFData, nil) as Data? else {
            return nil
        }
        return encrypted.base64EncodedString()
    }

    private static func aes128CBCEncryptBase64(_ data: Data, key: String, iv: String) -> String? {
        let keyData = Data(key.utf8)
        let ivData = Data(iv.utf8)
        guard keyData.count == kCCKeySizeAES128, ivData.count == kCCBlockSizeAES128 else { return nil }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                keyData.withUnsafeBytes { keyPtr in
                    ivData.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress,
                            kCCKeySizeAES128,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress,
                            data.count,
                            outPtr.baseAddress,
                            capacity,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.removeSubrange(outLen..<capacity)
        return out.base64EncodedString()
    }

    private static func mergeLoginData(_ data: [String: Any], into cookies: inout [String: String], defaultLoginType: Int) {
        if let musicKey = data["musickey"] as? String, !musicKey.isEmpty {
            cookies["musickey"] = musicKey
            cookies["qm_keyst"] = musicKey
            cookies["qqmusic_key"] = musicKey
        }
        let exactID = (data["str_musicid"] as? String) ?? ""
        if !exactID.isEmpty && exactID != "0" {
            cookies["str_musicid"] = exactID
            cookies["uin"] = exactID
            cookies["qqmusic_uin"] = exactID
        } else if let musicID = data["musicid"] as? NSNumber, musicID.int64Value > 0 {
            let uid = musicID.stringValue
            cookies["uin"] = uid
            cookies["str_musicid"] = uid
            cookies["qqmusic_uin"] = uid
        } else if let musicID = data["musicid"] as? String, !musicID.isEmpty && musicID != "0" {
            cookies["uin"] = musicID
            cookies["str_musicid"] = musicID
            cookies["qqmusic_uin"] = musicID
        }
        let loginType = (data["loginType"] as? Int) ?? defaultLoginType
        cookies["music_login_type"] = String(loginType)
        cookies["tmeLoginType"] = String(loginType)
        cookies["login_type"] = String(loginType)
        if loginType == 1, let uid = cookies["uin"], !uid.isEmpty {
            cookies["wxuin"] = uid.hasPrefix("o") ? uid : "o\(uid)"
        }
        for key in ["encryptUin", "openid", "unionid", "refresh_token", "refresh_key", "musickeyCreateTime", "keyExpiresIn", "nick", "logo"] {
            let value = (data[key] as? String) ?? (data[key] as? NSNumber)?.stringValue ?? ""
            if !value.isEmpty { cookies[key] = value }
        }
        if loginType == 1, let openid = cookies["openid"], !openid.isEmpty {
            cookies["wxopenid"] = openid
        }
        if let euin = cookies["encryptUin"], !euin.isEmpty {
            cookies["euin"] = euin
        }
    }

    private func qrHandshakeCookies(for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        return qrHandshakeCookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            let matchesHost = host == bare || (domain.hasPrefix(".") && host.hasSuffix("." + bare))
            let matchesPath = path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).hasPrefix("/")))
            return matchesHost && matchesPath && (!cookie.isSecure || url.scheme == "https")
                && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }.sorted { $0.path.count > $1.path.count }
    }

    private func qrHandshakeCookieHeader(for url: URL, includeQRSignature: Bool = false) -> String {
        var pairs = qrHandshakeCookies(for: url)
            .filter { !includeQRSignature || $0.name != "qrsig" }
            .map { "\($0.name)=\($0.value)" }
        if includeQRSignature, !qrSig.isEmpty { pairs.append("qrsig=\(qrSig)") }
        return pairs.joined(separator: "; ")
    }

    private func collectQRCookies(from response: URLResponse) {
        guard let http = response as? HTTPURLResponse, let url = http.url else { return }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key)] = (value as? [String])?.joined(separator: ", ") ?? String(describing: value)
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) where !cookie.name.isEmpty {
            qrHandshakeCookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            if let expires = cookie.expiresDate, expires <= Date() { continue }
            qrHandshakeCookies.append(cookie)
            qrCookies[cookie.name] = cookie.value
        }
    }

    private static func isQQHostURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "qq.com" || host.hasSuffix(".qq.com")
    }

    private static func parsePTUI(_ text: String) -> (code: String, url: String?, nickname: String)? {
        guard let open = text.firstIndex(of: "("), let close = text.lastIndex(of: ")") else { return nil }
        let inner = String(text[text.index(after: open)..<close])
        let pattern = #"'((?:\\.|[^'\\])*)'|"((?:\\.|[^"\\])*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let parts = regex.matches(in: inner, range: NSRange(inner.startIndex..., in: inner)).compactMap { match -> String? in
            let index = match.range(at: 1).location != NSNotFound ? 1 : 2
            guard let range = Range(match.range(at: index), in: inner) else { return nil }
            return String(inner[range])
                .replacingOccurrences(of: "\\'", with: "'")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        guard parts.count >= 5 else { return nil }
        let url = parts.dropFirst().first { $0.hasPrefix("https://") || $0.hasPrefix("http://") }
        return (parts[0], url, parts.last ?? "")
    }

    private static func extractOAuthCode(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else { return nil }
        return items.first(where: { $0.name == "code" })?.value
    }

    private static func qrFormEncode(_ fields: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.keys.sorted().map { key in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let v = (fields[key] ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    private static func regexCaptures(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return [] }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }

    private static func hash33(_ t: String) -> Int {
        var e: Double = 0
        for unit in t.utf16 {
            e = e + Double(toInt32Shift(e)) + Double(unit)
        }
        return Int(toInt32(e) & 0x7FFF_FFFF)
    }

    private static func hash5381(_ t: String) -> Int {
        var e: Double = 5381
        for unit in t.utf16 {
            e = e + Double(toInt32Shift(e)) + Double(unit)
        }
        return Int(toInt32(e) & 0x7FFF_FFFF)
    }

    private static func toInt32Shift(_ d: Double) -> Int32 {
        let u = toUInt32(d)
        return Int32(bitPattern: u &* 32)
    }

    private static func toInt32(_ d: Double) -> Int32 {
        Int32(bitPattern: toUInt32(d))
    }

    private static func toUInt32(_ d: Double) -> UInt32 {
        var r = d.truncatingRemainder(dividingBy: 4294967296.0)
        if r < 0 { r += 4294967296.0 }
        return UInt32(r)
    }
}

private final class QQNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - 登录数据搬运

@MainActor
extension QQMusicAuth {
    /// 登录数据导出：本机保存的全部 QQ 音乐账号。
    func loginTransferRecords() -> [LoginTransferAccount] {
        records.map { record in
            LoginTransferAccount(platform: .qq, userID: record.uin, nickname: record.nickname,
                                 avatarURL: record.avatarURL.isEmpty ? nil : record.avatarURL,
                                 vipBadge: record.vipBadge, credentials: record.cookies)
        }
    }

    /// 登录数据导入：只补新账号，不切换当前会话；返回新增数量。
    @discardableResult
    func importLoginTransfer(_ incoming: [LoginTransferAccount]) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        var next = records
        let existing = Set(next.map(\.uin))
        var added = 0
        for item in incoming where item.platform == .qq {
            guard !item.userID.isEmpty, !existing.contains(item.userID),
                  Self.hasCredential(in: item.credentials) else { continue }
            let otherCount = next.count + AccountStore.shared.savedAccounts.count + ExtraPlatformAuthStore.shared.savedAccounts.count
            guard otherCount < AccountSlotPolicy.maxAccounts else { throw LoginTransferService.Failure.limit }
            next.append(SavedRecord(uin: item.userID,
                                    nickname: item.nickname.isEmpty ? "QQ音乐用户" : item.nickname,
                                    vipBadge: item.vipBadge ?? "",
                                    avatarURL: item.avatarURL ?? "",
                                    cookies: item.credentials))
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

// MARK: - 其他已保存账号的歌单（跨账号，只读）

extension QQMusicAuth {
    /// 「创建的歌单」里跨账号展示用的轻量行。
    struct SavedPlaylistRow: Identifiable, Hashable {
        let id: String
        let name: String
        let coverURL: String
        let trackCount: Int
        var dirid: Int = 0
    }

    /// 用某个已保存账号自己的 cookie 读它创建的歌单，不切会话、不依赖 isLoggedIn。
    func createdPlaylists(credentials: [String: String], uin: String, limit: Int = 100) async -> [SavedPlaylistRow] {
        guard !uin.isEmpty, !credentials.isEmpty else { return [] }
        let lk = Self.loginKey(from: credentials)
        let lt = Self.loginType(from: credentials)
        var comm: [String: Any] = [
            "ct": 24, "cv": 0,
            "uin": Int64(uin) ?? 0, "qq": uin,
            "platform": "yqq", "tmeLoginType": lt, "format": "json",
        ]
        if !lk.isEmpty { comm["authst"] = lk }
        let payload: [String: Any] = [
            "comm": comm,
            "req_1": [
                "module": "music.musichallSong.PlayListDataServer",
                "method": "GetUserPlaylist",
                "param": ["uin": Int64(uin) ?? 0, "sin": 0, "size": limit, "order": 1],
            ],
        ]
        let header = Self.playlistCookieHeader(credentials)
        // 主路径：Web 个人主页接口。用非激活账号自己的票据查 musicu GetUserPlaylist 会返回
        // 500003/860100001（服务端限制），所以先走这里，musicu 只做兜底。
        if let web = await Self.webCreatedPlaylists(uin: uin, cookieHeader: header, credentials: credentials),
           !web.isEmpty {
            return web
        }
        guard let json = await Self.postMusicuRaw(payload, cookieHeader: header),
              let list = Self.extractPlaylistArray(from: json) else { return [] }
        var seen = Set<String>()
        return list.compactMap { item -> SavedPlaylistRow? in
            let dissid = Self.string(item["dissid"] ?? item["dirId"] ?? item["tid"])
            guard !dissid.isEmpty, seen.insert(dissid).inserted else { return nil }
            let name = Self.string(item["dissname"] ?? item["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let cover = Self.string(item["logo"] ?? item["picurl"])
            let dirid = Self.intValue(item["dirid"] ?? item["dirId"])
            return SavedPlaylistRow(id: dissid, name: name, coverURL: cover, trackCount: Self.trackCount(from: item), dirid: dirid)
        }
    }

    /// 只读取曲目，用于跨账号歌单的详情页。
    func playlistTracks(dissid: String, credentials: [String: String], uin: String) async -> [Track] {
        guard !dissid.isEmpty, !credentials.isEmpty else { return [] }
        let header = Self.playlistCookieHeader(credentials)
        let bust = Int(Date().timeIntervalSince1970 * 1000)
        let urlString = "https://c.y.qq.com/qzone/fcg-bin/fcg_ucc_getcdinfo_byids_cp.fcg?type=1&json=1&utf8=1&onlysong=0&new_format=1&disstid=\(dissid)&loginUin=\(uin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&_=\(bust)"
        guard let root = await Self.httpGetJSON(urlString, cookieHeader: header, referer: "https://y.qq.com/n/yqq/playlist"),
              let cdlist = root["cdlist"] as? [[String: Any]],
              let cd = cdlist.first,
              let songs = cd["songlist"] as? [[String: Any]] else { return [] }
        return songs.enumerated().compactMap { decodeQQTrack($0.element, fallbackIndex: $0.offset, register: false) }
    }

    /// 用该账号自己的票据读取「我喜欢」歌单，供全平台收藏聚合使用。
    /// Web 创建列表不一定带出「我喜欢」；优先从 App 的 PlaylistBaseRead 查 dirid=201，
    /// 与 Android 的 allAccountLiked 保持一致，找不到时再回退到约定的 201。
    func likedPlaylistTracks(credentials: [String: String], uin: String) async -> [Track]? {
        guard !uin.isEmpty, !credentials.isEmpty else { return nil }
        let likedNames: Set<String> = ["我喜欢", "我的喜欢", "我喜欢的音乐", "喜欢的音乐"]
        var likedID = "201"
        if let base = await Self.postAppMusicu(
            module: "music.musicasset.PlaylistBaseRead",
            method: "GetPlaylistByUin",
            param: ["uin": uin],
            uin: uin,
            cookies: credentials
        ), let rawRows = base["v_playlist"] as? [[String: Any]] {
            let rows = Self.playlistRows(from: rawRows)
            if let liked = rows.first(where: { $0.dirid == 201 || likedNames.contains($0.name) }) {
                likedID = liked.id
            }
        }
        let tracks = await playlistTracks(dissid: likedID, credentials: credentials, uin: uin)
        if !tracks.isEmpty { return tracks }
        let header = Self.playlistCookieHeader(credentials)
        return await fetchPlaylistDetailViaMusicu(
            dissid: likedID, uin: uin, cookies: credentials, header: header
        ).tracks
    }

    /// Web 端个人主页的「我创建的歌单」，只要 cookie 就能读，不看激活会话。
    /// 参数与安卓侧 `createdPlaylistsFor` 对齐（g_tk / loginUin / hostUin）：缺这几个字段时
    /// 服务端给的是另一份数据，`songnum` 缺失、曲目数只能从 subtitle 里猜，曾出现 0 首和 829682 首。
    private static func webCreatedPlaylists(uin: String,
                                            cookieHeader: String,
                                            credentials: [String: String]) async -> [SavedPlaylistRow]? {
        let bust = Int(Date().timeIntervalSince1970 * 1000)
        let gtk = calcGtk(credentials)
        let urls = [
            "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?ct=24&cv=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&cid=205360838&userid=\(uin)&reqfrom=1&reqtype=0&g_tk=\(gtk)&loginUin=\(uin)&hostUin=0&_=\(bust)",
            "https://c.y.qq.com/rsc/fcgi-bin/fcg_user_created_diss?hostUin=0&hostuin=\(uin)&sin=0&size=200&g_tk=\(gtk)&loginUin=\(uin)&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0&_=\(bust)",
        ]
        for url in urls {
            guard let root = await httpGetJSON(url, cookieHeader: cookieHeader, referer: "https://y.qq.com/"),
                  let data = root["data"] as? [String: Any] else { continue }
            let list = (data["mydiss"] as? [String: Any])?["list"] as? [[String: Any]]
                ?? data["disslist"] as? [[String: Any]]
                ?? []
            let rows = playlistRows(from: list)
            if !rows.isEmpty { return rows }
        }
        return nil
    }

    private static func playlistRows(from list: [[String: Any]]) -> [SavedPlaylistRow] {
        var seen = Set<String>()
        return list.compactMap { item -> SavedPlaylistRow? in
            // `fcg_user_created_diss` 的字段是 tid / diss_name / diss_cover / song_cnt，
            // `fcg_get_profile_homepage` 的 mydiss.list 才是 dissid / dissname / logo / songnum，
            // 两套都要认，否则名字与封面为空、整行被丢掉。
            let dirid = intValue(item["dirid"] ?? item["dirId"])
            let dissid = nonZeroID(item["dissid"] ?? item["tid"] ?? item["diss_id"] ?? item["id"])
            guard !dissid.isEmpty else { return nil }
            let name = firstNonEmpty(
                item["diss_name"], item["dissname"], item["dir_name"],
                item["dirName"], item["name"], item["title"]
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            // QZone 背景音乐不是歌单（web 端给的是 dirid=205、tid=0 的空条目）。
            if dirid == 205 || name.contains("QZone") || name.contains("背景音乐") { return nil }
            guard !name.isEmpty, seen.insert(dissid).inserted else { return nil }
            let cover = firstNonEmpty(
                item["diss_cover"], item["logo"], item["picurl"],
                item["cover"], item["dir_pic_url"]
            )
            return SavedPlaylistRow(id: dissid, name: name, coverURL: cover, trackCount: trackCount(from: item), dirid: dirid)
        }
    }

    /// 曲目数：优先 songnum / song_cnt / num0，全都缺失时才从「332首」这类 subtitle 兜底。
    private static func trackCount(from item: [String: Any]) -> Int {
        for key in ["songnum", "song_cnt", "num0"] {
            if let value = item[key] as? Int, value > 0 { return value }
            if let value = Int(string(item[key])), value > 0 { return value }
        }
        return trackCount(fromSubtitle: string(item["subtitle"]))
    }

    /// `subtitle` 形如「332首    1.5万次播放」，只取「N首」前面的数字，避免把播放次数等其它数字拼进去。
    private static func trackCount(fromSubtitle text: String) -> Int {
        guard let range = text.range(of: #"(\d+)\s*首"#, options: .regularExpression) else { return 0 }
        let match = String(text[range])
        let digits = match.prefix(while: { $0.isNumber })
        return Int(digits) ?? 0
    }

    private static func string(_ value: Any?) -> String {
        if let text = value as? String { return text }
        if let number = value as? Int { return String(number) }
        if let number = value as? Int64 { return String(number) }
        if let number = value as? Double { return String(Int64(number)) }
        return ""
    }
}
