import Foundation
import SwiftUI
import WebKit

/// Apple Music 网页会话 (`media-user-token` + AMPWebPlay `devToken`) 认证配置与登录弹窗。
enum AppleMusicAuthConfig {
    static let baseURL = "https://amp-api.music.apple.com"
    static let edgeBaseURL = "https://amp-api-edge.music.apple.com"
    static let webHomeURL = "https://music.apple.com/"
    static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
    static let fallbackAvatarURL = "https://is1-ssl.mzstatic.com/image/thumb/Purple221/v4/ef/cf/1e/efcf1ef2-c20a-0363-c9eb-4f1de6bad7ec/musicValkyrie-0-0-1x_U007epad-0-1-0-85-220.png/512x512bb.jpg"

    // Public AMPWebPlay web-player developer token (rotates ~every 70 days; refreshed dynamically from music.apple.com bundle when nearing expiry).
    static let fallbackDevToken = "eyJ0eXAiOiJKV1QiLCJhbGciOiJFUzI1NiIsImtpZCI6IldlYlBsYXlLaWQifQ.eyJpc3MiOiJBTVBXZWJQbGF5IiwiaWF0IjoxNzk2MTY0Mzc4LCJleHAiOjE4MDIyMTIzNzgsInJvb3RfaHR0cHNfb3JpZ2luIjpbImFwcGxlLmNvbSJdfQ.ZGvTwzo5y9urc1EO5ZC6RXtMNVwvVW7M9VC76YnRKir4C6jz5D_ZCY5xbRY8cRxDWL6TfNNtdYQtXbHYJM8o3w"
    static let fallbackDevTokenExpMS: Double = 1_802_212_378_000
    static let devTokenKeepMarginMS: Double = 7 * 24 * 3600 * 1000
}

enum AppleMusicAuthHelper {
    private static let cachedDevTokenKey = "antunes.applemusic.devToken.v1"

    static func currentDevToken() -> String {
        if let saved = UserDefaults.standard.string(forKey: cachedDevTokenKey),
           devTokenUsable(saved) {
            return saved
        }
        return AppleMusicAuthConfig.fallbackDevToken
    }

    static func looksLikeJWT(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        return parts.count == 3 && parts[0].hasPrefix("eyJ") && parts[1].hasPrefix("eyJ")
    }

    static func jwtExpMS(_ token: String) -> Double {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return 0 }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = base64.count % 4
        if rem > 0 { base64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        let exp = (json["exp"] as? Double) ?? Double(json["exp"] as? Int64 ?? 0)
        return exp > 0 ? exp * 1000 : 0
    }

    static func devTokenUsable(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let exp = token == AppleMusicAuthConfig.fallbackDevToken
            ? AppleMusicAuthConfig.fallbackDevTokenExpMS
            : jwtExpMS(token)
        if exp <= 0 { return true }
        return Date().timeIntervalSince1970 * 1000 < exp - AppleMusicAuthConfig.devTokenKeepMarginMS
    }

    static func refreshDevToken(force: Bool = false) async -> String {
        let existing = currentDevToken()
        if !force && devTokenUsable(existing) { return existing }
        guard let homeURL = URL(string: AppleMusicAuthConfig.webHomeURL) else { return existing }
        var req = URLRequest(url: homeURL)
        req.timeoutInterval = 10
        req.setValue(AppleMusicAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (homeData, _) = try? await URLSession.shared.data(for: req),
              let html = String(data: homeData, encoding: .utf8),
              let scriptRange = html.range(of: #"/assets/index~[A-Za-z0-9_-]+\.js"#, options: .regularExpression) else {
            return existing
        }
        let bundlePath = String(html[scriptRange])
        guard let bundleURL = URL(string: "https://music.apple.com" + bundlePath) else { return existing }
        var bundleReq = URLRequest(url: bundleURL)
        bundleReq.timeoutInterval = 15
        bundleReq.setValue(AppleMusicAuthConfig.webUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bundleData, _) = try? await URLSession.shared.data(for: bundleReq),
              let js = String(data: bundleData, encoding: .utf8) else {
            return existing
        }
        let patterns = [
            #"\$a="(eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)""#,
            #"const\s+[A-Za-z0-9_$]+\s*=\s*"(eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)""#,
            #""(eyJhbGciOiJFUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6[^"]+)""#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: js, range: NSRange(js.startIndex..., in: js)),
               match.numberOfRanges > 1,
               let r = Range(match.range(at: 1), in: js) {
                let token = String(js[r])
                if looksLikeJWT(token) {
                    UserDefaults.standard.set(token, forKey: cachedDevTokenKey)
                    return token
                }
            }
        }
        return existing
    }

    static func tokenFromCookieHeader(_ header: String) -> String {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        for part in trimmed.split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if kv.lowercased().hasPrefix("media-user-token=") {
                let raw = String(kv.dropFirst("media-user-token=".count))
                return raw.removingPercentEncoding ?? raw
            }
        }
        if !trimmed.contains("=") && !trimmed.contains(";") && trimmed.count >= 40 {
            return trimmed
        }
        return ""
    }

    static func regionLabel(for storefront: String) -> String {
        let key = storefront.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let map: [String: String] = [
            "cn": "国区", "us": "美区", "hk": "港区", "mo": "澳门", "tw": "台湾",
            "jp": "日区", "kr": "韩区", "sg": "新加坡", "my": "马来西亚", "th": "泰国",
            "au": "澳区", "gb": "英区", "de": "德区", "fr": "法区", "ca": "加拿大",
            "nz": "新西兰", "in": "印度", "tr": "土耳其", "br": "巴西", "mx": "墨西哥",
        ]
        if AppLanguage.isChinese, let label = map[key] { return label }
        return key.uppercased()
    }
}

@MainActor
final class AppleMusicWebLoginController: NSObject, ObservableObject, WKNavigationDelegate {
    struct LoginResult {
        let credentials: [String: String]
        let nickname: String
        let avatarURL: String
    }

    @Published var isLoading = true
    @Published var isFinishing = false
    @Published var statusText = L("正在打开 Apple Music 登录页…")
    @Published var errorMessage: String?

    let webView: WKWebView
    private let onComplete: (Result<LoginResult, Error>) -> Void
    private var completed = false
    private var pollTask: Task<Void, Never>?

    init(onComplete: @escaping (Result<LoginResult, Error>) -> Void) {
        self.onComplete = onComplete
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.customUserAgent = AppleMusicAuthConfig.webUserAgent
        if let url = URL(string: AppleMusicAuthConfig.webHomeURL) {
            webView.load(URLRequest(url: url))
        }
        startCookiePolling()
    }

    func cancel() {
        completed = true
        pollTask?.cancel()
        pollTask = nil
        webView.stopLoading()
    }

    func completeManually() {
        guard !completed, !isFinishing else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cookies = await self.readAppleMusicCookies()
            let token = self.extractToken(from: cookies)
            let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            if token.isEmpty {
                self.errorMessage = L("尚未检测到 Apple Music 登录状态，请先在页面右上角登录 Apple 账号后再点「完成登录」")
                return
            }
            await self.tryComplete(token: token, cookieHeader: header, silentOnFailure: false)
        }
    }

    private func startCookiePolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self, !self.completed, !self.isFinishing else { continue }
                let cookies = await self.readAppleMusicCookies()
                let token = self.extractToken(from: cookies)
                if !token.isEmpty {
                    let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                    await self.tryComplete(token: token, cookieHeader: header, silentOnFailure: true)
                }
            }
        }
    }

    private func readAppleMusicCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { all in
                let filtered = all.filter {
                    let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    return domain == "apple.com" || domain.hasSuffix(".apple.com")
                }
                cont.resume(returning: filtered)
            }
        }
    }

    private func extractToken(from cookies: [HTTPCookie]) -> String {
        if let exact = cookies.first(where: { $0.name.lowercased() == "media-user-token" && !$0.value.isEmpty }) {
            return exact.value.removingPercentEncoding ?? exact.value
        }
        return ""
    }

    private func readWebAvatarURL() async -> String {
        let js = """
        (function(){
          var imgs = document.querySelectorAll('img');
          for (var i = 0; i < imgs.length; i++) {
            var img = imgs[i];
            var src = img.currentSrc || img.src || '';
            if (!src || src.indexOf('http') !== 0) continue;
            var cls = ((img.className || '') + ' ' + (img.alt || '') + ' ' + ((img.closest('button,a') && (img.closest('button,a').getAttribute('aria-label') || img.closest('button,a').className)) || '')).toLowerCase();
            if (/avatar|profile|account|user|账户|帳戶|账号|帳號/.test(cls)) {
              if (!/apple-music-og|defaultartwork|social-profile-default/i.test(src)) return src;
            }
          }
          return '';
        })();
        """
        return await withCheckedContinuation { cont in
            webView.evaluateJavaScript(js) { value, _ in
                cont.resume(returning: (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            }
        }
    }

    private func tryComplete(token: String, cookieHeader: String, silentOnFailure: Bool) async {
        guard !completed, !isFinishing else { return }
        isFinishing = true
        errorMessage = nil
        statusText = L("正在完成 Apple Music 授权…")
        defer { if !completed { isFinishing = false } }

        do {
            let devToken = await AppleMusicAuthHelper.refreshDevToken()
            let domAvatar = await readWebAvatarURL()
            var tempCreds: [String: String] = [
                "token": token,
                "dev": devToken,
                "cookie": cookieHeader,
            ]
            if !domAvatar.isEmpty {
                tempCreds["web_avatar"] = domAvatar
            }
            let profile = try await AppleMusicAPI.shared.readProfile(credentials: tempCreds)
            var finalCreds: [String: String] = [
                "userid": profile.userID,
                "token": token,
                "dev": devToken,
                "cookie": cookieHeader,
                "storefront": profile.storefront,
                "nickname": profile.nickname,
                "avatar": profile.avatarURL,
                "signature": profile.signature,
                "vipBadge": profile.vipBadge,
            ]
            if !domAvatar.isEmpty {
                finalCreds["web_avatar"] = domAvatar
            }
            completed = true
            pollTask?.cancel()
            onComplete(.success(LoginResult(
                credentials: finalCreds,
                nickname: profile.nickname,
                avatarURL: profile.avatarURL
            )))
        } catch {
            if !silentOnFailure {
                errorMessage = error.localizedDescription
                statusText = L("登录未完成，请重试")
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        if !isFinishing {
            statusText = L("请在页面中登录 Apple Music 账号")
        }
        Task { @MainActor [weak self] in
            guard let self, !self.completed, !self.isFinishing else { return }
            let cookies = await self.readAppleMusicCookies()
            let token = self.extractToken(from: cookies)
            if !token.isEmpty {
                let header = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                await self.tryComplete(token: token, cookieHeader: header, silentOnFailure: true)
            }
        }
    }
}

#if os(iOS)
private struct AppleMusicWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#else
private struct AppleMusicWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif

struct AppleMusicWebLoginSheet: View {
    @StateObject private var controller: AppleMusicWebLoginController
    let onCancel: () -> Void

    init(
        onComplete: @escaping (Result<AppleMusicWebLoginController.LoginResult, Error>) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _controller = StateObject(wrappedValue: AppleMusicWebLoginController(onComplete: onComplete))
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

                AppleMusicWebViewRepresentable(webView: controller.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle(Text("登录 Apple Music"))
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
