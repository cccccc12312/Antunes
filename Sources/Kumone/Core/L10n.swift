import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case zhHans = "zh-Hans"
    case en

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return L("跟随系统")
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }

    public var locale: Locale {
        switch self {
        case .system: return .autoupdatingCurrent
        case .zhHans: return Locale(identifier: "zh-Hans")
        case .en: return Locale(identifier: "en")
        }
    }

    public static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: "settings.appLanguage") ?? "") ?? .system
    }

    public static var isChinese: Bool {
        switch current {
        case .zhHans: return true
        case .en: return false
        case .system:
            let preferred = Locale.preferredLanguages.first ?? Locale.current.language.languageCode?.identifier ?? "zh"
            return preferred.lowercased().hasPrefix("zh")
        }
    }

    public static var bundle: Bundle {
        let lang = current
        if lang != .system,
           let path = Bundle.main.path(forResource: lang.rawValue, ofType: "lproj"),
           let sub = Bundle(path: path) {
            return sub
        }
        return .main
    }

    public static func applySystemPreference(_ value: AppLanguage) {
        switch value {
        case .system:
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .zhHans, .en:
            UserDefaults.standard.set([value.rawValue], forKey: "AppleLanguages")
        }
    }
}

/// Runtime localization lookup respecting the in-app `AppLanguage` override
/// (falling back to `Bundle.main` when set to Follow System).
@inline(__always)
public func L(_ key: String) -> String {
    AppLanguage.bundle.localizedString(forKey: key, value: nil, table: nil)
}
