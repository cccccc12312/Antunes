import SwiftUI
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct QQLoginEmbeddedView: View {
    var onSuccess: () -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case sms = "短信登录"
        case web = "网页登录"
        case cookie = "Cookie 导入"

        var id: String { rawValue }
    }

    private struct SecurityVerifyTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    @ObservedObject private var qqAuth = QQMusicAuth.shared

    @State private var mode: Mode = .qr
    @State private var qrChannel: QQMusicAuth.QRChannel = .qq
    @State private var qrImageData: Data?
    @State private var qrStatus = "正在获取二维码…"
    @State private var qrExpired = false
    @State private var qrLoading = false
    @State private var qrError: String?
    @State private var qrTask: Task<Void, Never>?

    @State private var isWebLoading = true
    @State private var isSyncing = false
    @State private var webError: String?

    @State private var phone = ""
    @State private var smsCode = ""
    @State private var smsCooldown = 0
    @State private var smsSending = false
    @State private var smsLoggingIn = false
    @State private var smsMessage: String?
    @State private var smsError: String?
    @State private var cooldownTask: Task<Void, Never>?
    @State private var securityVerifyTarget: SecurityVerifyTarget?

    @State private var cookieInput = ""
    @State private var isImportingCookie = false
    @State private var cookieError: String?

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $mode) {
                ForEach(Mode.allCases) { item in
                    Text(LocalizedStringKey(item.rawValue)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .disabled(isSyncing || isImportingCookie || smsLoggingIn)

            switch mode {
            case .qr:
                qrLoginPanel
            case .sms:
                smsLoginPanel
            case .web:
                webLoginPanel
            case .cookie:
                cookieImportPanel
            }
        }
        .onChange(of: mode) { next in
            if next == .qr {
                startQRFlow()
            } else {
                stopQRFlow()
            }
        }
        .onChange(of: qrChannel) { _ in
            if mode == .qr {
                startQRFlow()
            }
        }
        .onDisappear {
            stopQRFlow()
            cooldownTask?.cancel()
        }
        .sheet(item: $securityVerifyTarget) { target in
            QQSecurityVerificationSheet(
                url: target.url,
                onComplete: {
                    securityVerifyTarget = nil
                    sendSmsCode(isRetryAfterVerify: true)
                },
                onCancel: {
                    securityVerifyTarget = nil
                    smsError = "已取消安全验证，请重试"
                }
            )
        }
    }

    // MARK: - Official QR Login

    private var qrLoginPanel: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack(spacing: 10) {
                    ForEach(QQMusicAuth.QRChannel.allCases) { channel in
                        let selected = qrChannel == channel
                        Button {
                            qrChannel = channel
                        } label: {
                            Text(LocalizedStringKey(channel.rawValue))
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .background(
                                    selected ? Theme.accent : Color.secondary.opacity(0.12),
                                    in: Capsule()
                                )
                                .foregroundStyle(selected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 8)

                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.08), radius: 10, y: 3)

                    if let qrImageData, let img = platformImage(from: qrImageData) {
                        img
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(14)
                            .opacity(qrExpired ? 0.22 : 1)
                    } else if qrLoading {
                        ProgressView()
                    } else {
                        Image(systemName: "qrcode")
                            .font(.system(size: 56))
                            .foregroundStyle(.secondary)
                    }

                    if qrExpired {
                        Button {
                            startQRFlow()
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise.circle.fill")
                                    .font(.system(size: 32))
                                Text("点击刷新")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(14)
                            .appMaterial(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 210, height: 210)

                Text(qrStatus)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                if let qrError {
                    Text(qrError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Text(qrChannel == .qq
                     ? "使用手机 QQ 扫描上方二维码授权登录。单设备可截图后在手机 QQ 扫一扫相册识别。"
                     : "使用手机微信扫描上方二维码授权登录。微信可能不支持本机相册识别，建议用另一台设备扫码。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)

                Button {
                    startQRFlow()
                } label: {
                    Label("刷新二维码", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .tint(Theme.accent)
                .disabled(qrLoading)
            }
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .onAppear {
            if qrImageData == nil && qrTask == nil {
                startQRFlow()
            }
        }
    }

    private func platformImage(from data: Data) -> Image? {
        #if canImport(UIKit)
        return UIImage(data: data).map { Image(uiImage: $0) }
        #elseif canImport(AppKit)
        return NSImage(data: data).map { Image(nsImage: $0) }
        #else
        return nil
        #endif
    }

    private func stopQRFlow() {
        qrTask?.cancel()
        qrTask = nil
        qqAuth.cancelQRLogin()
    }

    private func startQRFlow() {
        stopQRFlow()
        let channel = qrChannel
        qrImageData = nil
        qrExpired = false
        qrError = nil
        qrLoading = true
        qrStatus = "正在获取二维码…"

        qrTask = Task { @MainActor in
            do {
                let data = try await qqAuth.startQRLogin(channel: channel)
                guard !Task.isCancelled else { return }
                qrImageData = data
                qrLoading = false
                qrStatus = channel == .qq ? "请使用手机 QQ 扫码登录" : "请使用手机微信扫码登录"

                var consecutiveErrors = 0
                while !Task.isCancelled {
                    if channel == .qq {
                        try? await Task.sleep(for: .seconds(2))
                    }
                    guard !Task.isCancelled else { return }
                    do {
                        let state = try await qqAuth.pollQRLogin(channel: channel)
                        guard !Task.isCancelled else { return }
                        consecutiveErrors = 0
                        switch state {
                        case .waiting:
                            qrStatus = channel == .qq ? "请使用手机 QQ 扫码登录" : "请使用手机微信扫码登录"
                        case .scanned:
                            qrStatus = "已扫码，请在手机上确认登录…"
                        case .success:
                            ToastCenter.shared.show("✓ QQ 音乐登录成功")
                            onSuccess()
                            return
                        case .expired:
                            qrExpired = true
                            qrStatus = "二维码已过期，请点击刷新"
                            return
                        case .error(let msg):
                            qrError = msg
                            qrStatus = "登录未完成"
                            return
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        // 单设备切屏到 QQ/微信期间网络可能短暂中断，保留原二维码继续重试
                        consecutiveErrors += 1
                        if consecutiveErrors >= 15 {
                            qrError = error.localizedDescription
                            qrStatus = "网络异常，请刷新重试"
                            return
                        }
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                qrLoading = false
                qrError = error.localizedDescription
                qrStatus = "二维码获取失败"
            }
        }
    }

    // MARK: - SMS Login

    private var smsLoginPanel: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text("输入手机号接收短信验证码登录 QQ 音乐（如触发安全验证，请按弹窗提示完成后继续）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    Text("+86")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("手机号码", text: $phone)
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .onChange(of: phone) { next in
                            let clean = next.filter(\.isNumber)
                            if clean != next { phone = clean }
                        }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 8) {
                    TextField("验证码", text: $smsCode)
                        .textFieldStyle(.plain)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .onChange(of: smsCode) { next in
                            let clean = next.filter(\.isNumber)
                            if clean != next { smsCode = clean }
                        }

                    Button {
                        sendSmsCode(isRetryAfterVerify: false)
                    } label: {
                        if smsSending {
                            ProgressView().controlSize(.small)
                        } else if smsCooldown > 0 {
                            Text("\(smsCooldown)s")
                                .font(.caption.monospacedDigit())
                        } else {
                            Text("获取验证码")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
                    .disabled(smsSending || smsCooldown > 0 || phone.count < 6 || smsLoggingIn)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if let smsMessage {
                    Text(smsMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let smsError {
                    Text(smsError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    signInWithSms()
                } label: {
                    HStack(spacing: 6) {
                        if smsLoggingIn {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(smsLoggingIn ? "登录中…" : "登录")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
                .disabled(smsLoggingIn || phone.count < 6 || smsCode.count < 4)
            }
            .padding(16)
        }
    }

    private func sendSmsCode(isRetryAfterVerify: Bool) {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPhone.count >= 6, !smsSending, smsCooldown == 0 else { return }
        smsSending = true
        smsMessage = nil
        smsError = nil
        Task { @MainActor in
            defer { smsSending = false }
            do {
                if let securityURL = try await qqAuth.sendSmsCode(phone: trimmedPhone) {
                    if isRetryAfterVerify {
                        smsError = "QQ 音乐的安全验证没有通过，请重试或改用其他登录方式（20276）"
                    } else {
                        securityVerifyTarget = SecurityVerifyTarget(url: securityURL)
                    }
                    return
                }
                smsMessage = "验证码已发送"
                smsCooldown = 60
                cooldownTask?.cancel()
                cooldownTask = Task {
                    while smsCooldown > 0, !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        smsCooldown = max(0, smsCooldown - 1)
                    }
                }
            } catch is CancellationError {
            } catch {
                smsError = error.localizedDescription
            }
        }
    }

    private func signInWithSms() {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = smsCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPhone.count >= 6, trimmedCode.count >= 4, !smsLoggingIn else { return }
        smsLoggingIn = true
        smsMessage = nil
        smsError = nil
        Task { @MainActor in
            defer { smsLoggingIn = false }
            do {
                try await qqAuth.loginBySms(phone: trimmedPhone, code: trimmedCode)
                ToastCenter.shared.show("✓ QQ 音乐登录成功")
                onSuccess()
            } catch is CancellationError {
            } catch {
                smsError = error.localizedDescription
            }
        }
    }

    // MARK: - Web Login

    private var webLoginPanel: some View {
        VStack(spacing: 0) {
            Text("在下方网页右上角点「登录」，完成后手动点击下方「同步登录状态」")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

            ZStack {
                QQWebView(isLoading: $isWebLoading)
                if isWebLoading {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("正在加载 QQ 音乐…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .appMaterial(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 8) {
                if let webError {
                    Text(webError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    syncWebCookies()
                } label: {
                    HStack(spacing: 6) {
                        if isSyncing {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在读取登录状态…")
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                            Text("同步登录状态")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
                .disabled(isSyncing)
            }
            .padding(16)
            .background(.bar)
        }
    }

    private func syncWebCookies() {
        isSyncing = true
        webError = nil
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { allCookies in
            Task { @MainActor in
                defer { isSyncing = false }
                do {
                    try await qqAuth.syncFromWebCookies(allCookies)
                    ToastCenter.shared.show("✓ QQ 音乐登录成功")
                    onSuccess()
                } catch {
                    webError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Cookie Import

    private var cookieImportPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("电脑浏览器打开 https://y.qq.com 登录 QQ 后，按 F12 → Network → 刷新页面，点任意请求，复制 Request Headers 里的整段 Cookie 粘贴到下方")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextEditor(text: $cookieInput)
                    .font(.system(size: 12.5, design: .monospaced))
                    .frame(minHeight: 160)
                    .padding(8)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if cookieInput.isEmpty {
                            Text("uin=…; qm_keyst=…")
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                    }

                if let cookieError {
                    Text(cookieError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button {
                    importCookie()
                } label: {
                    HStack(spacing: 6) {
                        if isImportingCookie {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isImportingCookie ? "验证中…" : "验证并登录")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
                .disabled(isImportingCookie || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
        }
    }

    private func importCookie() {
        let raw = cookieInput
        isImportingCookie = true
        cookieError = nil
        Task {
            defer { isImportingCookie = false }
            do {
                try await qqAuth.importCookieHeader(raw)
                ToastCenter.shared.show("✓ QQ 音乐登录成功")
                onSuccess()
            } catch {
                cookieError = error.localizedDescription
            }
        }
    }
}

// MARK: - Embedded WebView

#if os(iOS)
private struct QQWebView: UIViewRepresentable {
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = QQMusicAuth.webLoginUserAgent
        webView.load(URLRequest(url: QQMusicAuth.webLoginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: QQWebView
        init(parent: QQWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}
#elseif os(macOS)
private struct QQWebView: NSViewRepresentable {
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = QQMusicAuth.webLoginUserAgent
        webView.load(URLRequest(url: QQMusicAuth.webLoginURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: QQWebView
        init(parent: QQWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}
#endif

// MARK: - QQ Security Verification Sheet (20276)

private struct QQSecurityVerificationSheet: View {
    let url: URL
    let onComplete: () -> Void
    let onCancel: () -> Void

    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("取消", action: onCancel)
                Spacer()
                Text("QQ 音乐安全验证")
                    .font(.headline)
                Spacer()
                Button("已完成验证", action: onComplete)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ZStack {
                QQURLWebView(url: url, isLoading: $isLoading)
                if isLoading {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 540)
        #endif
    }
}

#if os(iOS)
private struct QQURLWebView: UIViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: QQURLWebView
        init(parent: QQURLWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}
#elseif os(macOS)
private struct QQURLWebView: NSViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: QQURLWebView
        init(parent: QQURLWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}
#endif
