import Foundation

/// 一个可随剪贴板搬走的登录账号：平台 + 账号标识 + 凭证。
/// 与三个存储（网易云 `SavedMusicAccounts`、QQ `QQMusicAuth`、其余平台 `ExtraPlatformAuthStore`）
/// 的私有记录一一对应，导入导出都经过同一套校验。
struct LoginTransferAccount: Codable, Equatable, Identifiable {
    let platform: MusicPlatform
    let userID: String
    var nickname: String
    var avatarURL: String?
    var vipBadge: String?
    var credentials: [String: String]

    var id: String { "\(platform.scopePrefix):\(userID)" }
}

/// 导出/导入共用的交换格式（安卓侧同一格式，见 `app.js` 的 `loginTransfer`）。
enum LoginTransferService {
    static let formatID = "antunes-login"
    static let version = 1
    /// 单次导入的上限，防止误贴入超大文本。
    static let maxAccounts = 100
    static let maxBytes = 5_000_000

    struct Payload: Codable, Equatable {
        let format: String
        let version: Int
        let accounts: [LoginTransferAccount]
    }

    enum Failure: LocalizedError {
        case empty
        case invalid
        case limit

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "没有可导出的登录数据，请先登录账号。", bundle: AppLanguage.bundle)
            case .invalid: return String(localized: "剪贴板中没有有效的 Antunes 登录数据，或数据版本不受支持。", bundle: AppLanguage.bundle)
            case .limit: return AccountSlotPolicy.limitReachedMessage
            }
        }
    }

    /// 把本机全部平台已保存的账号打包成 JSON 文本。
    @MainActor
    static func exportText() throws -> String {
        let accounts = AccountStore.shared.loginTransferRecords()
            + QQMusicAuth.shared.loginTransferRecords()
            + ExtraPlatformAuthStore.shared.loginTransferRecords()
        guard !accounts.isEmpty else { throw Failure.empty }
        let payload = Payload(format: formatID, version: version, accounts: accounts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }

    /// Coda 的导出格式（`coda-login` v1），字段名与本项目略有不同，直接兼容读取。
    private struct CodaPayload: Decodable {
        struct Account: Decodable {
            let id: String
            let provider: MusicPlatform
            let userID: String
            let nickname: String
            let credentials: [String: String]
            let avatarURL: String?
        }

        let format: String
        let version: Int
        let accounts: [Account]
    }

    /// 解析剪贴板文本：优先自家格式，其次兼容 Coda 导出的 `coda-login`。
    private static func decodeAccounts(_ text: String) -> [LoginTransferAccount]? {
        guard text.utf8.count <= maxBytes else { return nil }
        if let payload = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)),
           payload.format == formatID, payload.version == version,
           !payload.accounts.isEmpty, payload.accounts.count <= maxAccounts {
            return payload.accounts
        }
        if let legacy = try? JSONDecoder().decode(CodaPayload.self, from: Data(text.utf8)),
           legacy.format == "coda-login", legacy.version == 1,
           !legacy.accounts.isEmpty, legacy.accounts.count <= maxAccounts {
            return legacy.accounts.map { account in
                LoginTransferAccount(platform: account.provider, userID: account.userID,
                                     nickname: account.nickname, avatarURL: account.avatarURL,
                                     vipBadge: nil, credentials: account.credentials)
            }
        }
        return nil
    }

    /// 校验整包后按平台分发写入；返回新增的账号数，已存在的账号会跳过。
    @MainActor
    @discardableResult
    static func importText(_ text: String) throws -> Int {
        guard let accounts = decodeAccounts(text) else { throw Failure.invalid }

        var seen = Set<String>()
        for item in accounts {
            guard isValid(item), seen.insert(item.id).inserted else { throw Failure.invalid }
        }

        var imported = 0
        imported += try AccountStore.shared.importLoginTransfer(accounts.filter { $0.platform == .netease })
        imported += try QQMusicAuth.shared.importLoginTransfer(accounts.filter { $0.platform == .qq })
        imported += try ExtraPlatformAuthStore.shared.importLoginTransfer(accounts.filter { $0.platform.isExtraPlatform })
        return imported
    }

    private static func isValid(_ item: LoginTransferAccount) -> Bool {
        guard !item.userID.isEmpty, item.userID != "0", !item.credentials.isEmpty else { return false }
        switch item.platform {
        case .netease:
            return (Int(item.userID) ?? 0) > 0 && item.credentials["MUSIC_U"]?.isEmpty == false
        case .qq:
            // 有 uin 就必须能对上号，凭证里至少要有一个登录 key。
            let uin = item.credentials["uin"] ?? item.credentials["p_uin"] ?? ""
            guard uin.isEmpty || uin == item.userID else { return false }
            let keys = ["qm_keyst", "qqmusic_key", "p_skey", "skey", "wxrefresh_token"]
            return item.credentials.keys.contains { keys.contains($0) }
        case .kugou, .qishui, .bodian, .spotify, .appleMusic:
            return ExtraPlatformAuthStore.transferUserID(platform: item.platform, credentials: item.credentials) == item.userID
        }
    }
}
