import Foundation
import CryptoKit
import os.log

enum MusicAPIError: LocalizedError {
    case http(Int)
    case business(code: Int, message: String?)
    case needLogin
    case decoding(String)
    /// The first-launch questions have not been answered, so there is no host.
    case notConfigured

    var errorDescription: String? {
        switch self {
        case .http(let status): return String(localized: "网络错误 (\(status))", bundle: AppLanguage.bundle)
        case .business(let code, let message): return message ?? String(localized: "接口错误 (\(code))", bundle: AppLanguage.bundle)
        case .needLogin: return String(localized: "需要登录", bundle: AppLanguage.bundle)
        case .decoding: return String(localized: "数据加载失败，请稍后重试", bundle: AppLanguage.bundle)
        case .notConfigured: return String(localized: "请先完成首次使用的设置", bundle: AppLanguage.bundle)
        }
    }
}

/// Transport layer. Owns the cookie jar and performs eapi encrypted requests,
/// and the few plain web API ones eapi refuses. Hosts come from ``Upstream``.
final class MusicClient: @unchecked Sendable {
    static let shared: MusicClient = {
        #if DEBUG
        if KumonePaths.isOfflineUITest {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [OfflineUITestProtocol.self]
            return MusicClient(configuration: configuration)
        }
        #endif
        return MusicClient()
    }()

    private static let log = Logger(subsystem: "sb.moe.kumone", category: "api")
    private static let webUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // The desktop client the eapi requests speak as.
    private static let eapiUserAgent = "\(Upstream.clientName) 9.0.90/5038 (iPhone; iOS 16.2; zh_CN)"
    private static let eapiAppVersion = "3.1.17.204416"
    /// The player-url endpoint refuses a modern `appver` with
    /// `{"code":-460,"message":"检测到您的网络环境存在风险，请稍后再试"}`;
    /// iOS 端同样如此，所以这条路径仍按老客户端 2.9.7 说话。
    private static let eapiMediaAppVersion = "2.9.7"
    private static let eapiOSVersion = "Microsoft-Windows-10-Professional-build-19045-64bit"
    private static let eapiChannel = Upstream.tag

    /// The device ID the eapi header carries, made once and kept beside the
    /// cookies: the service trusts a device it has seen before, and a constant
    /// every install shares looks like no device at all. It is no secret, so
    /// it stays out of the keychain.
    static let deviceID: String = loadDeviceID(in: KumonePaths.applicationSupport)

    static func loadDeviceID(in directory: URL?) -> String {
        let url = directory?.appendingPathComponent("device-id")
        if let url, let data = try? Data(contentsOf: url),
           let stored = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           stored.count == 52, stored.allSatisfy(\.isHexDigit) {
            return stored
        }
        let hex = Array("0123456789ABCDEF")
        let id = String((0..<52).map { _ in hex.randomElement()! })
        if let url {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(id.utf8).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return id
    }

    private let session: URLSession
    private let cookieLock = NSLock()
    // Serialize mutations and disk snapshots without blocking cookie readers.
    private let cookieWriteLock = NSLock()
    private var cookies: [String: String] = [:]
    private static let bindingKey = "__kumone_session_binding"
    private var sessionBinding: String?
    private var authEpoch: UInt64 = 0
    private let cookieFileURL: URL?

    init(cookieDirectory: URL? = nil, configuration: URLSessionConfiguration? = nil, persistsCookies: Bool = true) {
        let config = configuration ?? URLSessionConfiguration.default
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)

        guard persistsCookies else { cookieFileURL = nil; return }

        let support = cookieDirectory ?? KumonePaths.applicationSupport
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let url = support.appendingPathComponent("cookies.json")
        cookieFileURL = url
        if let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            cookies = stored
            let savedBinding = cookies.removeValue(forKey: Self.bindingKey)
            sessionBinding = cookies["MUSIC_U"].map { savedBinding ?? Self.fingerprint($0) }
        }
    }

    // MARK: - Cookies

    var isLoggedIn: Bool { cookie(named: "MUSIC_U") != nil }

    /// Identifies the login across token renewals; a new sign-in gets a new binding.
    var authenticationFingerprint: String? {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return sessionBinding
    }

    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var authenticationState: (epoch: UInt64, binding: String?) {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return (authEpoch, sessionBinding)
    }

    private func isCurrent(_ authentication: (epoch: UInt64, binding: String?)) -> Bool {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return authentication.epoch == authEpoch || (authentication.binding != nil && authentication.binding == sessionBinding)
    }

    func authenticationCookies() -> [String: String] {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies.filter { ["MUSIC_U", "__csrf"].contains($0.key) }
    }

    func cookie(named name: String) -> String? {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return cookies[name]
    }

    @discardableResult
    func setCookies(_ new: [String: String], expectedEpoch: UInt64? = nil, preservingSession: Bool = false) -> Bool {
        cookieWriteLock.lock(); defer { cookieWriteLock.unlock() }
        cookieLock.lock()
        if let expectedEpoch, expectedEpoch != authEpoch { cookieLock.unlock(); return false }
        if let token = new["MUSIC_U"], token != cookies["MUSIC_U"] {
            authEpoch += 1
            if !preservingSession || sessionBinding == nil { sessionBinding = Self.fingerprint(token) }
        }
        for (k, v) in new where k != Self.bindingKey { cookies[k] = v }
        var snapshot = cookies
        snapshot[Self.bindingKey] = sessionBinding
        cookieLock.unlock()
        persist(snapshot)
        return true
    }

    /// Commit a verified sign-in durably before changing the live cookie jar.
    /// Disk failures leave the current authentication untouched.
    func replaceAuthentication(with authentication: [String: String]) throws {
        guard let token = authentication["MUSIC_U"], !token.isEmpty else { throw MusicAPIError.needLogin }
        cookieWriteLock.lock(); defer { cookieWriteLock.unlock() }
        cookieLock.lock()
        var snapshot = cookies
        cookieLock.unlock()
        snapshot.removeValue(forKey: "MUSIC_U")
        snapshot.removeValue(forKey: "__csrf")
        snapshot.merge(authentication.filter { ["MUSIC_U", "__csrf"].contains($0.key) }) { _, new in new }
        try commitAuthentication(snapshot, binding: Self.fingerprint(token))
    }

    /// The caller holds cookieWriteLock so a failed disk write cannot leave the
    /// persisted and live authentication states disagreeing.
    private func commitAuthentication(_ snapshot: [String: String], binding: String?) throws {
        if let cookieFileURL {
            var stored = snapshot
            stored[Self.bindingKey] = binding
            try JSONEncoder().encode(stored).write(to: cookieFileURL, options: .atomic)
        }
        cookieLock.lock()
        cookies = snapshot
        sessionBinding = binding
        authEpoch += 1
        cookieLock.unlock()
    }

    /// Ingests a `;;`-joined raw cookie string as returned by the QR login check.
    func ingestCookieString(_ raw: String) {
        var parsed: [String: String] = [:]
        for cookie in raw.components(separatedBy: ";;") {
            guard let pair = cookie.components(separatedBy: ";").first,
                  let eq = pair.firstIndex(of: "=") else { continue }
            let name = pair[..<eq].trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            parsed[name] = value
        }
        setCookies(parsed)
    }

    func clearAuthCookies() throws {
        cookieWriteLock.lock(); defer { cookieWriteLock.unlock() }
        cookieLock.lock()
        var snapshot = cookies
        cookieLock.unlock()
        snapshot.removeValue(forKey: "MUSIC_U")
        snapshot.removeValue(forKey: "__csrf")
        try commitAuthentication(snapshot, binding: nil)
    }

    private func persist(_ snapshot: [String: String]) {
        guard let cookieFileURL else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: cookieFileURL, options: .atomic)
        }
    }

    private func cookieHeader(extra: [String: String], overrides: [String: String] = [:],
                              snapshot: [String: String]? = nil) -> String {
        var all: [String: String]
        if let snapshot {
            all = snapshot
        } else {
            cookieLock.lock()
            all = cookies
            cookieLock.unlock()
        }
        for (k, v) in extra where all[k] == nil { all[k] = v }
        for (k, v) in overrides { all[k] = v }
        return all.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func absorbSetCookies(from response: HTTPURLResponse, url: URL, epoch: UInt64, preservingSession: Bool) -> Bool {
        guard let fields = response.allHeaderFields as? [String: String] else { return true }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !parsed.isEmpty else { return true }
        var new: [String: String] = [:]
        for c in parsed where !c.value.isEmpty && c.value != "\"\"" {
            new[c.name] = c.value
        }
        return setCookies(new, expectedEpoch: epoch, preservingSession: preservingSession)
    }

    // MARK: - Requests

    /// POST to `https://<web host>/api<path>` with a plain form, as a
    /// browser. Only for what the risk control refuses through the eapi
    /// with -460, 检测到您的网络环境存在风险: the phone-number login and
    /// following an artist.
    func api(_ path: String, _ form: [String: String] = [:]) async throws -> Data {
        let authentication = authenticationState
        guard let host = Upstream.webHost, let url = URL(string: "https://\(host)/api\(path)") else {
            throw MusicAPIError.notConfigured
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeader(extra: [:]), forHTTPHeaderField: "Cookie")
        request.httpBody = Self.encodeForm(form)
        return try await perform(request, authentication: authentication)
    }

    /// POST to `https://<interface host>/eapi<path>` with eapi encryption.
    /// The digest is computed over the corresponding `/api<path>` path.
    /// Sent as the desktop client from this install's device, header and
    /// cookie alike: the risk control
    /// refuses some writes from a client it does not recognize, so requests
    /// go this way unless they are refused through it.
    private func requestCredentials() -> (authentication: (epoch: UInt64, binding: String?), cookies: [String: String]) {
        cookieLock.lock(); defer { cookieLock.unlock() }
        return ((authEpoch, sessionBinding), cookies)
    }

    func weapi(_ path: String, _ payload: [String: Any] = [:],
               cookieOverrides: [String: String] = [:], absorbResponseCookies: Bool = true) async throws -> Data {
        let (authentication, cookieSnapshot) = requestCredentials()
        guard let host = Upstream.webHost, let url = URL(string: "https://\(host)/weapi\(path)") else {
            throw MusicAPIError.notConfigured
        }
        var body = payload
        body["csrf_token"] = cookieSnapshot["__csrf"] ?? ""
        body["e_r"] = false
        let form = try RequestCrypto.weapi(payload: JSONSerialization.data(withJSONObject: body))
        let extraCookies: [String: String] = [
            "os": "pc",
            "appver": Self.eapiAppVersion,
            "deviceId": Self.deviceID,
            "channel": Self.eapiChannel,
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeader(extra: extraCookies, overrides: cookieOverrides, snapshot: cookieSnapshot), forHTTPHeaderField: "Cookie")
        request.httpBody = Self.encodeForm(form)
        return try await perform(request, authentication: authentication, absorbResponseCookies: absorbResponseCookies)
    }

    func eapi(_ path: String, _ payload: [String: Any] = [:],
              headerOverrides: [String: String] = [:],
              cookieOverrides: [String: String] = [:], absorbResponseCookies: Bool = true,
              requiringAuthentication binding: String? = nil) async throws -> Data {
        let mediaPath = path.hasPrefix("/song/enhance/")
        if mediaPath && headerOverrides.isEmpty {
            let iosOverrides: [String: String] = [
                "os": "ios",
                "appver": "9.0.90",
                "osver": "16.2",
                "channel": "distribution",
            ]
            let data = try await sendEAPI(path, payload, headerOverrides: iosOverrides,
                                          cookieOverrides: cookieOverrides, absorbResponseCookies: absorbResponseCookies,
                                          requiringAuthentication: binding)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let code = obj["code"] as? Int, code == -460 {
                return try await sendEAPI(path, payload, headerOverrides: [:],
                                              cookieOverrides: cookieOverrides, absorbResponseCookies: absorbResponseCookies,
                                              requiringAuthentication: binding)
            }
            return data
        }
        return try await sendEAPI(path, payload, headerOverrides: headerOverrides,
                                  cookieOverrides: cookieOverrides, absorbResponseCookies: absorbResponseCookies,
                                  requiringAuthentication: binding)
    }

    private func sendEAPI(_ path: String, _ payload: [String: Any] = [:],
                          headerOverrides: [String: String] = [:],
                          cookieOverrides: [String: String] = [:], absorbResponseCookies: Bool = true,
                          requiringAuthentication binding: String? = nil) async throws -> Data {
        let (authentication, cookieSnapshot) = requestCredentials()
        if let binding, authentication.binding != binding { throw CancellationError() }
        guard let webHost = Upstream.webHost, let interfaceHost = Upstream.interfaceHost,
              let url = URL(string: "https://\(interfaceHost)/eapi\(path)") else {
            throw MusicAPIError.notConfigured
        }
        let apiPath = "/api" + path
        var body = payload
        let now = Date().timeIntervalSince1970
        let mediaPath = path.hasPrefix("/song/enhance/")
        var header: [String: String] = [
            "osver": headerOverrides["osver"] ?? Self.eapiOSVersion,
            "deviceId": Self.deviceID,
            "os": headerOverrides["os"] ?? "pc",
            "appver": headerOverrides["appver"] ?? (mediaPath ? Self.eapiMediaAppVersion : Self.eapiAppVersion),
            "versioncode": mediaPath && headerOverrides["os"] != "ios" ? "100" : "140",
            "mobilename": "",
            "buildver": String(Int(now)),
            "resolution": "1920x1080",
            "channel": headerOverrides["channel"] ?? Self.eapiChannel,
            "requestId": String(format: "%lld_%04d", Int64(now * 1000), Int(now * 1_000_000) % 1000),
            "__csrf": cookieSnapshot["__csrf"] ?? "",
        ]
        if let musicU = cookieSnapshot["MUSIC_U"] { header["MUSIC_U"] = musicU }
        if let nmtid = cookieSnapshot["NMTID"] { header["NMTID"] = nmtid }
        body["header"] = header
        body["e_r"] = false
        let json = try JSONSerialization.data(withJSONObject: body)
        let form = RequestCrypto.eapi(apiPath: apiPath, payload: json)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.eapiUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://\(webHost)", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeader(extra: header, overrides: cookieOverrides, snapshot: cookieSnapshot), forHTTPHeaderField: "Cookie")
        request.httpBody = Self.encodeForm(form)
        return try await perform(request, authentication: authentication, absorbResponseCookies: absorbResponseCookies)
    }

    private static func isTransientSocketError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .secureConnectionFailed, .notConnectedToInternet, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    private func perform(_ request: URLRequest, authentication: (epoch: UInt64, binding: String?), absorbResponseCookies: Bool = true) async throws -> Data {
        try Task.checkCancellation()
        // A request sent without a login carries no account's data, so a login
        // finishing while it is in flight does not make its answer stale.
        let anonymous = authentication.binding == nil
        guard anonymous || isCurrent(authentication) else { throw CancellationError() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch where Self.isTransientSocketError(error) {
            // 锁屏久放后连接池里的长连接容易被 NAT/运营商掐断，短暂停顿后强制新建连接重试一次。
            try await Task.sleep(nanoseconds: 350_000_000)
            try Task.checkCancellation()
            guard anonymous || isCurrent(authentication) else { throw CancellationError() }
            var retryRequest = request
            retryRequest.setValue("close", forHTTPHeaderField: "Connection")
            (data, response) = try await session.data(for: retryRequest)
        }
        guard anonymous || isCurrent(authentication) else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw MusicAPIError.http(-1) }
        let refreshSucceeded = request.url?.path == "/eapi/login/token/refresh"
            && (200..<300).contains(http.statusCode)
            && (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? Int == 200
        if absorbResponseCookies,
           !absorbSetCookies(from: http, url: request.url!, epoch: authentication.epoch, preservingSession: refreshSucceeded) {
            // A reply from before a token renewal still belongs to this login,
            // but its older Set-Cookie must not roll back the renewed credentials.
            guard isCurrent(authentication) else { throw CancellationError() }
        }
        guard (200..<300).contains(http.statusCode) else {
            Self.log.error("HTTP \(http.statusCode) for \(request.url?.path ?? "?")")
            throw MusicAPIError.http(http.statusCode)
        }
        return data
    }

    /// Performs a request and decodes the response, surfacing business-level errors.
    func decoded<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = obj["code"] as? Int, code != 200 {
            if code == 301 { throw MusicAPIError.needLogin }
            let message = (obj["message"] as? String) ?? (obj["msg"] as? String)
            throw MusicAPIError.business(code: code, message: message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            Self.log.error("Decoding \(String(describing: T.self)) failed: \(error)")
            throw MusicAPIError.decoding(String(describing: error))
        }
    }

    func playlistCoverWebRequest(_ path: String, _ payload: [String: Any], binding: String) async throws -> Data {
        let (authentication, cookieSnapshot) = requestCredentials()
        guard authentication.binding == binding else { throw CancellationError() }
        guard let host = Upstream.webHost, let url = URL(string: "https://\(host)/weapi\(path)") else {
            throw MusicAPIError.notConfigured
        }
        var body = payload
        body["csrf_token"] = cookieSnapshot["__csrf"] ?? ""
        body["e_r"] = false
        let form = try RequestCrypto.weapi(payload: JSONSerialization.data(withJSONObject: body))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://\(host)/", forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(cookieHeader(extra: [:], snapshot: cookieSnapshot), forHTTPHeaderField: "Cookie")
        request.httpBody = Self.encodeForm(form)
        return try await perform(request, authentication: authentication, absorbResponseCookies: false)
    }

    static func playlistCoverPath(_ key: String) -> String? {
        guard !key.isEmpty, key.utf8.count <= 512 else { return nil }
        let relative = key.hasPrefix("/") ? String(key.dropFirst()) : key
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = parts.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
        return encoded.count == parts.count ? encoded.joined(separator: "/") : nil
    }

    /// NOS 上传域名由 LBS 下发，`nosup-hz1.127.net` 只是兜底默认值。
    /// 老代码把域名写死，桶换节点或被调度到别的上传机时会直接被拒。
    private func nosUploadHost(bucket: String) async -> String? {
        var components = URLComponents(string: "https://wanproxy.127.net/lbs")
        components?.queryItems = [URLQueryItem(name: "version", value: "1.0"),
                                  URLQueryItem(name: "bucketname", value: bucket)]
        guard let url = components?.url,
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hosts = object["upload"] as? [String] else { return nil }
        for host in hosts {
            let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty else { continue }
            // LBS 常下发 http://，统一升到 https（同一台机器 443 可用）。
            return "https://" + trimmed.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "https://", with: "")
        }
        return nil
    }

    func uploadPlaylistCoverJPEG(_ jpeg: Data, path: String, token: String, binding: String) async throws {
        guard authenticationFingerprint == binding else { throw CancellationError() }
        guard !jpeg.isEmpty, jpeg.count <= 768 * 1024,
              token.range(of: "^[!-~](?:[ -~]{0,4094}[!-~])?$", options: .regularExpression) != nil else {
            throw MusicAPIError.decoding("Invalid cover upload")
        }
        let host = await nosUploadHost(bucket: "yyimgs") ?? "https://nosup-hz1.127.net"
        guard let url = URL(string: "\(host)/yyimgs/\(path)?offset=0&complete=true&version=1.0") else {
            throw MusicAPIError.decoding("Invalid cover upload")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = jpeg
        request.timeoutInterval = 60
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "x-nos-token")
        // 跟着 3xx 走：上传机常把请求转到真正的存储节点，早先禁跳转会被判成失败。
        let (_, response) = try await session.data(for: request)
        guard authenticationFingerprint == binding else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<400).contains(status) else { throw MusicAPIError.http(status) }
    }

    private static func encodeForm(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = fields.map { key, value in
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(key)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}

#if DEBUG
private final class OfflineUITestProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
#endif
