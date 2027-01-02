import CommonCrypto
import CryptoKit
import Foundation
import Security
import SwiftUI
import WebKit

/// Spotify 桌面客户端 OAuth PKCE + Web Player (`sp_dc` + TOTP) 双通道认证与登录弹窗。
enum SpotifyAuthConfig {
    static let clientID = "65b708073fc0480ea92a077233ca87bd"
    static let redirectURI = "http://127.0.0.1:5588/login"
    static let webLoginURL = "https://accounts.spotify.com/login?continue=https%3A%2F%2Fopen.spotify.com%2F"
    static let authorizeURL = "https://accounts.spotify.com/authorize"
    static let tokenURL = "https://accounts.spotify.com/api/token"
    static let webTokenURL = "https://open.spotify.com/api/token"
    static let clientTokenURL = "https://clienttoken.spotify.com/v1/clienttoken"
    static let serverTimeURL = "https://open.spotify.com/api/server-time"
    static let webAppVersion = "1.2.52.442.g04c75e96"
    static let webPrefix = "spdc:"
    static let webUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    static let scopes = [
        "playlist-read", "playlist-read-private", "playlist-read-collaborative",
        "playlist-modify", "playlist-modify-private", "playlist-modify-public",
        "user-library-read", "user-library-modify", "user-read-private",
    ].joined(separator: " ")

    static let builtInTOTPSecrets: [String: [Int]] = [
        "59": [123, 105, 79, 70, 110, 59, 52, 125, 60, 49, 80, 70, 89, 75, 80, 86, 63, 53, 123, 37, 117, 49, 52, 93, 77, 62, 47, 86, 48, 104, 68, 72],
        "60": [79, 109, 69, 123, 90, 65, 46, 74, 94, 34, 58, 48, 70, 71, 92, 85, 122, 63, 91, 64, 87, 87],
        "61": [44, 55, 47, 42, 70, 40, 34, 114, 76, 74, 50, 111, 120, 97, 75, 76, 94, 102, 43, 69, 49, 120, 118, 80, 64, 78],
    ]

    static let secretDictionaryURLs = [
        "https://raw.githubusercontent.com/xyloflake/spot-secrets-go/refs/heads/main/secrets/secretDict.json",
        "https://cdn.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json",
        "https://fastly.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json",
        "https://gcore.jsdelivr.net/gh/xyloflake/spot-secrets-go@main/secrets/secretDict.json",
    ]
}

struct SpotifyTokenBundle: Codable, Equatable, Sendable {
    var access: String
    var refresh: String
    var expiresAtMS: Double
    var isWeb: Bool
    var clientID: String = ""
}

enum SpotifyWebTokenStatus: Sendable {
    case ok(access: String, expiresAtMS: Double, clientID: String)
    case anonymous
    case missing
    case rejected(Int)
    case network
    case error(Int, String)
}

enum SpotifyAuthHelper {
    private static let totpCacheKey = "antunes.spotify.totpSecrets.v1"
    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func sha256Base64URL(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func makeAuthorizeRequest() -> (url: URL, verifier: String, state: String) {
        let verifier = randomBase64URL(byteCount: 64)
        let state = randomBase64URL(byteCount: 16)
        let challenge = sha256Base64URL(verifier)
        var components = URLComponents(string: SpotifyAuthConfig.authorizeURL)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: SpotifyAuthConfig.clientID),
            URLQueryItem(name: "redirect_uri", value: SpotifyAuthConfig.redirectURI),
            URLQueryItem(name: "scope", value: SpotifyAuthConfig.scopes),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "state", value: state),
        ]
        return (components.url!, verifier, state)
    }

    static func requestOAuthTokens(fields: [String: String], keptRefresh: String) async throws -> SpotifyTokenBundle {
        var req = URLRequest(url: URL(string: SpotifyAuthConfig.tokenURL)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var merged = fields
        merged["client_id"] = SpotifyAuthConfig.clientID
        var form = URLComponents()
        form.queryItems = merged.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if (json["error"] as? String) == "invalid_grant" {
            throw SpotifyAPIError.authRequired(L("Spotify 登录已失效，请重新登录"))
        }
        let access = json["access_token"] as? String ?? ""
        let refresh = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? keptRefresh
        guard (200..<300).contains(status), !access.isEmpty, !refresh.isEmpty else {
            throw SpotifyAPIError.fromHTTP(status)
        }
        let expiresIn = max(60.0, (json["expires_in"] as? Double) ?? Double(json["expires_in"] as? Int ?? 3600))
        return SpotifyTokenBundle(
            access: access,
            refresh: refresh,
            expiresAtMS: Date().timeIntervalSince1970 * 1000 + expiresIn * 1000,
            isWeb: false
        )
    }

    // MARK: - TOTP & Web Player Token (`sp_dc`)

    private static func loadTOTPDict() -> [String: [Int]] {
        if let data = UserDefaults.standard.data(forKey: totpCacheKey),
           let dict = try? JSONDecoder().decode([String: [Int]].self, from: data),
           !dict.isEmpty {
            return dict
        }
        return SpotifyAuthConfig.builtInTOTPSecrets
    }

    private static func saveTOTPDict(_ dict: [String: [Int]]) {
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: totpCacheKey)
        }
    }

    static func latestTOTPSecret() -> (version: String, secretBytes: [UInt8])? {
        let dict = loadTOTPDict()
        var bestVersion = ""
        var bestNum = -1
        for (key, value) in dict where !value.isEmpty {
            if let n = Int(key), n > bestNum {
                bestNum = n
                bestVersion = key
            }
        }
        guard !bestVersion.isEmpty, let raw = dict[bestVersion] else { return nil }
        var nums: [String] = []
        nums.reserveCapacity(raw.count)
        for (i, v) in raw.enumerated() {
            let x = v ^ ((i % 33) + 9)
            guard (0...255).contains(x) else { return nil }
            nums.append(String(x))
        }
        // Raw ASCII digits string is used directly as the HMAC-SHA1 key (equivalent to base32 encode -> decode).
        return (bestVersion, Array(nums.joined().utf8))
    }

    static func totpCode(secretBytes: [UInt8], timeMS: Double) -> String {
        var counter = UInt64(max(0, floor(timeMS / 1000.0 / 30.0))).bigEndian
        let msg = withUnsafeBytes(of: &counter) { Array($0) }
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), secretBytes, secretBytes.count, msg, msg.count, &mac)
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let truncated =
            (UInt32(mac[offset] & 0x7f) << 24) |
            (UInt32(mac[offset + 1]) << 16) |
            (UInt32(mac[offset + 2]) << 8) |
            UInt32(mac[offset + 3])
        return String(format: "%06u", truncated % 1_000_000)
    }

    static func refreshTOTPSecrets() async -> Bool {
        for rawURL in SpotifyAuthConfig.secretDictionaryURLs {
            guard let url = URL(string: rawURL) else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 5
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode([String: [Int]].self, from: data),
                  decoded.values.contains(where: { !$0.isEmpty }) else { continue }
            saveTOTPDict(decoded)
            return true
        }
        return false
    }

    static func serverTimeMS() async -> Double {
        guard let url = URL(string: SpotifyAuthConfig.serverTimeURL) else {
            return Date().timeIntervalSince1970 * 1000
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue(SpotifyAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Origin")
        req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        if let (data, resp) = try? await URLSession.shared.data(for: req),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let raw = (obj["serverTime"] as? Double) ?? Double(obj["serverTime"] as? Int64 ?? 0)
            if raw > 0 {
                return raw > 1e12 ? raw : raw * 1000
            }
        }
        return Date().timeIntervalSince1970 * 1000
    }

    static func requestWebToken(spDc: String) async -> SpotifyWebTokenStatus {
        guard !spDc.isEmpty else { return .missing }
        var secret = latestTOTPSecret()
        if secret == nil {
            _ = await refreshTOTPSecrets()
            secret = latestTOTPSecret()
        }
        guard var activeSecret = secret else { return .error(0, "no-secret") }
        var last: SpotifyWebTokenStatus = .error(0, "unknown")

        for attempt in 0..<3 {
            let serverNow = await serverTimeMS()
            let localNow = Date().timeIntervalSince1970 * 1000
            var comp = URLComponents(string: SpotifyAuthConfig.webTokenURL)!
            comp.queryItems = [
                URLQueryItem(name: "reason", value: "init"),
                URLQueryItem(name: "productType", value: "web-player"),
                URLQueryItem(name: "totp", value: totpCode(secretBytes: activeSecret.secretBytes, timeMS: localNow)),
                URLQueryItem(name: "totpServer", value: totpCode(secretBytes: activeSecret.secretBytes, timeMS: serverNow)),
                URLQueryItem(name: "totpVer", value: activeSecret.version),
            ]
            var req = URLRequest(url: comp.url!)
            req.timeoutInterval = 12
            req.setValue(SpotifyAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            req.setValue("WebPlayer", forHTTPHeaderField: "App-Platform")
            req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Origin")
            req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
            req.setValue("sp_dc=\(spDc)", forHTTPHeaderField: "Cookie")

            let data: Data
            let status: Int
            do {
                let (d, r) = try await URLSession.shared.data(for: req)
                data = d
                status = (r as? HTTPURLResponse)?.statusCode ?? 0
            } catch {
                return .network
            }
            let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if (200..<300).contains(status),
               let token = body["accessToken"] as? String, !token.isEmpty,
               (body["isAnonymous"] as? Bool) != true {
                let exp = (body["accessTokenExpirationTimestampMs"] as? Double)
                    ?? Double(body["accessTokenExpirationTimestampMs"] as? Int64 ?? 0)
                let resolvedExp = exp > localNow ? exp : (localNow + 30 * 60 * 1000)
                let clientID = (body["clientId"] as? String) ?? ""
                return .ok(access: token, expiresAtMS: resolvedExp, clientID: clientID)
            }
            if (200..<300).contains(status), (body["isAnonymous"] as? Bool) == true {
                return .anonymous
            }
            if status == 401 || status == 403 {
                return .rejected(status)
            }
            let errObj = body["error"] as? [String: Any]
            let reason = (errObj?["message"] as? String) ?? (errObj?["code"] as? String) ?? (body["error"] as? String) ?? ""
            last = .error(status, String(reason.prefix(80)))
            if status == 400 || (body["totpVerExpired"] as? Bool) == true {
                if await refreshTOTPSecrets(), let updated = latestTOTPSecret(), updated.version != activeSecret.version {
                    activeSecret = updated
                    continue
                }
                if attempt == 0 { continue }
                break
            }
            break
        }
        return last
    }

    static func requestClientToken(clientID: String, deviceID: String) async -> (token: String, expiresAtMS: Double)? {
        guard !clientID.isEmpty, let url = URL(string: SpotifyAuthConfig.clientTokenURL) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(SpotifyAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://open.spotify.com", forHTTPHeaderField: "Origin")
        req.setValue("https://open.spotify.com/", forHTTPHeaderField: "Referer")
        let payload: [String: Any] = [
            "client_data": [
                "client_version": SpotifyAuthConfig.webAppVersion,
                "client_id": clientID,
                "js_sdk_data": [
                    "device_brand": "unknown",
                    "device_model": "unknown",
                    "os": "windows",
                    "os_version": "NT 10.0",
                    "device_id": deviceID,
                    "device_type": "computer",
                ],
            ],
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let granted = json["granted_token"] as? [String: Any],
              let token = granted["token"] as? String, !token.isEmpty else {
            return nil
        }
        let refreshSec = (granted["refresh_after_seconds"] as? Double)
            ?? Double(granted["refresh_after_seconds"] as? Int ?? 3600)
        let expiresSec = (granted["expires_after_seconds"] as? Double)
            ?? Double(granted["expires_after_seconds"] as? Int ?? 3600)
        let ttlSec = max(300.0, min(refreshSec, expiresSec))
        return (token, Date().timeIntervalSince1970 * 1000 + ttlSec * 1000)
    }

    // MARK: - Cookie-based OAuth Code Retry (for blank WKWebView consent/redirect)

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    static func authorizeCodeWithCookies(authorizeURL: URL, state: String, cookieHeader: String) async -> (code: String?, denied: Bool) {
        guard !cookieHeader.isEmpty else { return (nil, false) }
        var req = URLRequest(url: authorizeURL)
        req.timeoutInterval = 12
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              let loc = http.value(forHTTPHeaderField: "Location"),
              let locURL = URL(string: loc),
              let comps = URLComponents(url: locURL, resolvingAgainstBaseURL: false) else {
            return (nil, false)
        }
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        if let st = items["state"], st != state { return (nil, false) }
        if items["error"] == "access_denied" { return (nil, true) }
        if let code = items["code"], !code.isEmpty { return (code, false) }
        return (nil, false)
    }
}

// MARK: - WebView Login Session & SwiftUI Sheet

@MainActor
final class SpotifyWebLoginController: NSObject, ObservableObject, WKNavigationDelegate {
    @Published var isLoading = true
    @Published var statusText = L("正在打开 Spotify 登录页…")
    @Published var errorMessage: String?
    @Published var isFinishing = false

    let webView: WKWebView
    private var completed = false
    private var pollTask: Task<Void, Never>?
    private let onComplete: (Result<SpotifyLoginResult, Error>) -> Void

    struct SpotifyLoginResult {
        let credentials: [String: String]
        let nickname: String
        let avatarURL: String
    }

    init(onComplete: @escaping (Result<SpotifyLoginResult, Error>) -> Void) {
        self.onComplete = onComplete

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        self.webView = web
        super.init()
        web.navigationDelegate = self
        if let url = URL(string: SpotifyAuthConfig.webLoginURL) {
            web.load(URLRequest(url: url))
        }
        startCookiePolling()
    }

    func cancel() {
        pollTask?.cancel()
        pollTask = nil
        webView.stopLoading()
    }

    private func startCookiePolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(800))
                guard let self, !self.completed, !self.isFinishing else { continue }
                let cookies = await self.readSpotifyCookies()
                if let spDc = cookies.first(where: { $0.name == "sp_dc" && !$0.value.isEmpty })?.value {
                    await self.tryComplete(spDc: spDc, silentOnAnonymous: true)
                }
            }
        }
    }

    func completeManually() {
        guard !completed, !isFinishing else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cookies = await self.readSpotifyCookies()
            let spDc = cookies.first(where: { $0.name == "sp_dc" })?.value ?? ""
            await self.tryComplete(spDc: spDc, silentOnAnonymous: false)
        }
    }

    private func readSpotifyCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { all in
                let filtered = all.filter {
                    let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    return domain == "spotify.com" || domain.hasSuffix(".spotify.com")
                }
                cont.resume(returning: filtered)
            }
        }
    }

    private func tryComplete(spDc: String, silentOnAnonymous: Bool) async {
        guard !completed, !isFinishing else { return }
        isFinishing = true
        errorMessage = nil
        statusText = L("正在完成 Spotify 授权…")
        defer { if !completed { isFinishing = false } }

        do {
            let web = await SpotifyAuthHelper.requestWebToken(spDc: spDc)
            let bundle: SpotifyTokenBundle
            switch web {
            case .ok(let access, let expiresAtMS, let clientID):
                bundle = SpotifyTokenBundle(
                    access: access,
                    refresh: SpotifyAuthConfig.webPrefix + spDc,
                    expiresAtMS: expiresAtMS,
                    isWeb: true,
                    clientID: clientID
                )
            case .anonymous:
                if silentOnAnonymous {
                    statusText = L("请在页面中完成 Spotify 账号登录")
                    return
                }
                throw SpotifyAPIError.refused(L("Spotify 还没有完成登录，请在页面内完成验证后再点「完成登录」"))
            case .missing:
                if silentOnAnonymous { return }
                throw SpotifyAPIError.refused(L("尚未检测到 Spotify 登录状态，请先在页面内完成登录"))
            case .network:
                throw SpotifyAPIError.network(L("Spotify 暂时无法访问，请检查网络或代理后重试"))
            case .rejected(let http):
                throw SpotifyAPIError.refused(String(format: L("Spotify 拒绝了网页登录（HTTP %d）"), http))
            case .error(let http, let reason):
                if http == 429 {
                    throw SpotifyAPIError.rateLimited(L("Spotify 请求过于频繁，请稍后再试"))
                }
                throw SpotifyAPIError.refused(reason.isEmpty ? L("Spotify 登录未完成，请重试") : reason)
            }

            let grant = UUID().uuidString
            let tempCredentials: [String: String] = [
                "grant": grant,
                "refresh_token": bundle.refresh,
                "access_token": bundle.access,
                "expires_at": String(Int64(bundle.expiresAtMS)),
                "client_id": bundle.clientID,
            ]
            SpotifyMusicAPI.shared.storeTokenBundle(bundle, forGrant: grant)
            let profile = try await SpotifyMusicAPI.shared.readProfile(credentials: tempCredentials)
            let finalCredentials: [String: String] = [
                "userid": profile.userID,
                "grant": grant,
                "refresh_token": bundle.refresh,
                "access_token": bundle.access,
                "expires_at": String(Int64(bundle.expiresAtMS)),
                "client_id": bundle.clientID,
                "nickname": profile.nickname,
                "avatar": profile.avatarURL,
            ]
            completed = true
            pollTask?.cancel()
            onComplete(.success(SpotifyLoginResult(
                credentials: finalCredentials,
                nickname: profile.nickname,
                avatarURL: profile.avatarURL
            )))
        } catch {
            if !silentOnAnonymous {
                errorMessage = error.localizedDescription
                statusText = L("登录未完成，请重试")
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        if !isFinishing {
            statusText = L("请在页面中登录 Spotify 账号")
        }
        Task { @MainActor [weak self] in
            guard let self, !self.completed, !self.isFinishing else { return }
            let cookies = await self.readSpotifyCookies()
            if let spDc = cookies.first(where: { $0.name == "sp_dc" && !$0.value.isEmpty })?.value {
                await self.tryComplete(spDc: spDc, silentOnAnonymous: true)
            }
        }
    }
}

#if os(iOS)
private struct SpotifyWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
private struct SpotifyWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

struct SpotifyWebLoginSheet: View {
    @StateObject private var controller: SpotifyWebLoginController
    let onCancel: () -> Void

    init(
        onComplete: @escaping (Result<SpotifyWebLoginController.SpotifyLoginResult, Error>) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _controller = StateObject(wrappedValue: SpotifyWebLoginController(onComplete: onComplete))
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if controller.isLoading || controller.isFinishing {
                        ProgressView().controlSize(.small)
                    }
                    Text(controller.errorMessage ?? controller.statusText)
                        .font(.caption)
                        .foregroundStyle(controller.errorMessage != nil ? Color.red : Color.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)

                SpotifyWebViewRepresentable(webView: controller.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(Text("登录 Spotify"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        controller.cancel()
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成登录") {
                        controller.completeManually()
                    }
                    .disabled(controller.isFinishing)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 660)
        #endif
        .onDisappear {
            controller.cancel()
        }
    }
}
