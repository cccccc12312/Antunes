import CoreImage.CIFilterBuiltins
import SwiftUI
import WebKit

/// 酷狗音乐 / 汽水音乐 / 波点音乐 的登录内嵌视图（供 `LoginSheet` 复用）。
struct ExtraPlatformLoginView: View {
    let platform: MusicPlatform
    let onSuccess: () -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case qr = "扫码登录"
        case sms = "短信登录"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .qr
    @State private var qrImage: PlatformImage?
    @State private var status = "正在获取二维码…"
    @State private var refreshToken = UUID()
    @State private var isSaving = false
    @State private var pendingBodianKey: String?

    @State private var phone = ""
    @State private var smsCode = ""
    @State private var smsCooldown = 0
    @State private var smsSending = false
    @State private var smsLoggingIn = false
    @State private var smsMessage: String?
    @State private var smsError: String?
    @State private var cooldownTask: Task<Void, Never>?
    @State private var showingSpotifyWeb = false
    @State private var showingAppleMusicWeb = false

    @StateObject private var qishuiAuth = QishuiMusicAPI(diagnostics: true)

    private var supportsSms: Bool {
        platform == .kugou || platform == .qishui
    }

    var body: some View {
        VStack(spacing: 16) {
            if platform == .spotify {
                spotifyPanel
            } else if platform == .appleMusic {
                appleMusicPanel
            } else {
                if supportsSms {
                    Picker("", selection: $mode) {
                        ForEach(Mode.allCases) { item in
                            Text(LocalizedStringKey(item.rawValue)).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                    .disabled(isSaving || smsLoggingIn)
                }

                if supportsSms && mode == .sms {
                    smsPanel
                } else {
                    qrPanel
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .task(id: "\(platform.rawValue)-\(mode.rawValue)-\(refreshToken.uuidString)") {
            guard platform != .spotify, platform != .appleMusic, mode == .qr || !supportsSms else { return }
            await runLogin()
        }
        .sheet(isPresented: $showingSpotifyWeb) {
            SpotifyWebLoginSheet(
                onComplete: { result in
                    showingSpotifyWeb = false
                    switch result {
                    case .success(let info):
                        Task {
                            isSaving = true
                            status = L("正在保存 Spotify 登录状态…")
                            do {
                                try await ExtraPlatformAuthStore.shared.saveAndActivate(
                                    platform: .spotify,
                                    credentials: info.credentials,
                                    nickname: info.nickname,
                                    avatarURL: info.avatarURL
                                )
                                onSuccess()
                            } catch {
                                status = error.localizedDescription
                            }
                            isSaving = false
                        }
                    case .failure(let error):
                        status = error.localizedDescription
                    }
                },
                onCancel: {
                    showingSpotifyWeb = false
                }
            )
        }
        .sheet(isPresented: $showingAppleMusicWeb) {
            AppleMusicWebLoginSheet(
                onComplete: { result in
                    showingAppleMusicWeb = false
                    switch result {
                    case .success(let info):
                        Task {
                            isSaving = true
                            status = L("正在保存 Apple Music 登录状态…")
                            do {
                                try await ExtraPlatformAuthStore.shared.saveAndActivate(
                                    platform: .appleMusic,
                                    credentials: info.credentials,
                                    nickname: info.nickname,
                                    avatarURL: info.avatarURL
                                )
                                onSuccess()
                            } catch {
                                status = error.localizedDescription
                            }
                            isSaving = false
                        }
                    case .failure(let error):
                        status = error.localizedDescription
                    }
                },
                onCancel: {
                    showingAppleMusicWeb = false
                }
            )
        }
        .onChange(of: platform) { _ in
            mode = .qr
            resetSmsState()
            qishuiAuth.cancelLogin()
        }
        .onChange(of: mode) { next in
            smsError = nil
            smsMessage = nil
            if next != .qr {
                qishuiAuth.cancelLogin()
            }
        }
        .onDisappear {
            cooldownTask?.cancel()
            qishuiAuth.cancelLogin()
            if platform == .bodian, let key = pendingBodianKey {
                BodianMusicAPI.shared.cancelLogin(key)
            }
        }
        .sheet(isPresented: Binding(
            get: { qishuiAuth.verificationWebView != nil },
            set: { if !$0 { qishuiAuth.cancelVerification() } }
        )) {
            if let web = qishuiAuth.verificationWebView {
                QishuiSecurityVerificationSheet(webView: web, onCancel: { qishuiAuth.cancelVerification() })
            }
        }
    }

    private var spotifyPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(Color(red: 29 / 255, green: 185 / 255, blue: 84 / 255))

            Text("登录 Spotify 同步歌单、推荐、收藏与歌词")
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Text("不提供 Spotify 官方音源：播放时将自动在其他已登录平台或自定义音源中匹配同一首歌。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if !status.isEmpty && status != "正在获取二维码…" {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            Button {
                showingSpotifyWeb = true
            } label: {
                if isSaving {
                    ProgressView().controlSize(.small)
                } else {
                    Text("打开 Spotify 登录页")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 29 / 255, green: 185 / 255, blue: 84 / 255))
            .disabled(isSaving)
        }
        .padding(.vertical, 12)
    }

    private var appleMusicPanel: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.note.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(Color(red: 250 / 255, green: 45 / 255, blue: 72 / 255))

            Text("登录 Apple Music 同步资料库、歌单、推荐与逐字歌词")
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Text("不提供 Apple Music 官方音源：播放时将自动在其他已登录平台或自定义音源中匹配同一首歌。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if !status.isEmpty && status != "正在获取二维码…" {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            Button {
                showingAppleMusicWeb = true
            } label: {
                if isSaving {
                    ProgressView().controlSize(.small)
                } else {
                    Text("打开 Apple Music 登录页")
                        .font(.subheadline.weight(.semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 250 / 255, green: 45 / 255, blue: 72 / 255))
            .disabled(isSaving)
        }
        .padding(.vertical, 12)
    }

    private var qrPanel: some View {
        VStack(spacing: 16) {
            Text(hintText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 210, height: 210)
                    .shadow(color: .black.opacity(0.08), radius: 10, y: 4)

                if let qrImage {
                    #if os(macOS)
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 186, height: 186)
                    #else
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 186, height: 186)
                    #endif
                } else {
                    ProgressView()
                }
            }

            Text(status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Button("刷新二维码") {
                refreshToken = UUID()
            }
            .buttonStyle(.bordered)
            .disabled(isSaving)
        }
    }

    private var smsPanel: some View {
        VStack(spacing: 12) {
            Text("输入手机号接收短信验证码登录\(platform.displayName)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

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
            .padding(.vertical, 11)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 24)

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
                    sendSmsCode()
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
                .disabled(smsSending || smsCooldown > 0 || phone.count < 6 || smsLoggingIn || isSaving)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 24)

            if let smsMessage {
                Text(smsMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            if let smsError {
                Text(smsError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            Button {
                signInWithSms()
            } label: {
                HStack(spacing: 6) {
                    if smsLoggingIn || isSaving {
                        ProgressView().controlSize(.small).tint(.white)
                    }
                    Text((smsLoggingIn || isSaving) ? "登录中…" : "登录")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    Capsule().fill(canSubmitSms ? AnyShapeStyle(Theme.accentGradient)
                                                : AnyShapeStyle(Color.secondary.opacity(0.25)))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmitSms)
            .padding(.horizontal, 24)
            .padding(.top, 4)
        }
        .frame(minHeight: 240)
    }

    private var canSubmitSms: Bool {
        !smsLoggingIn && !isSaving && phone.count >= 6 && smsCode.count >= 4
    }

    private func resetSmsState() {
        cooldownTask?.cancel()
        cooldownTask = nil
        smsCooldown = 0
        smsSending = false
        smsLoggingIn = false
        smsMessage = nil
        smsError = nil
        smsCode = ""
    }

    private func startCooldown() {
        smsCooldown = 60
        cooldownTask?.cancel()
        cooldownTask = Task {
            while smsCooldown > 0, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                smsCooldown = max(0, smsCooldown - 1)
            }
        }
    }

    private func sendSmsCode() {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPhone.count >= 6, !smsSending, smsCooldown == 0 else { return }
        smsSending = true
        smsMessage = nil
        smsError = nil
        Task {
            defer { smsSending = false }
            do {
                if platform == .kugou {
                    try await KugouMusicAPI.shared.sendSmsCode(phone: trimmedPhone)
                } else if platform == .qishui {
                    try await qishuiAuth.sendSmsCode(phone: trimmedPhone)
                }
                smsMessage = "验证码已发送"
                startCooldown()
            } catch is CancellationError {
            } catch {
                smsError = error.localizedDescription
            }
        }
    }

    private func signInWithSms() {
        guard canSubmitSms else { return }
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCode = smsCode.trimmingCharacters(in: .whitespacesAndNewlines)
        smsLoggingIn = true
        smsMessage = nil
        smsError = nil
        Task {
            defer { smsLoggingIn = false }
            do {
                var credentials: [String: String] = [:]
                if platform == .kugou {
                    credentials = try await KugouMusicAPI.shared.loginBySms(phone: trimmedPhone, code: trimmedCode)
                } else if platform == .qishui {
                    credentials = try await qishuiAuth.loginBySms(phone: trimmedPhone, code: trimmedCode)
                }
                guard !credentials.isEmpty else { return }
                await complete(credentials: credentials)
            } catch is CancellationError {
            } catch {
                smsError = error.localizedDescription
            }
        }
    }

    private var hintText: String {
        switch platform {
        case .kugou: return "请使用酷狗音乐 App 扫描二维码并确认登录"
        case .qishui: return "请使用已登录的汽水音乐 App 扫描二维码并确认登录"
        case .bodian: return "请使用波点音乐 App 扫描二维码并确认登录"
        default: return "请扫描二维码确认登录"
        }
    }

    private func runLogin() async {
        qrImage = nil
        status = "正在获取二维码…"
        pendingBodianKey = nil

        do {
            switch platform {
            case .kugou:
                try await loginKugou()
            case .qishui:
                try await loginQishui()
            case .bodian:
                try await loginBodian()
            default:
                break
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled {
                status = error.localizedDescription
            }
        }
    }

    private func loginKugou() async throws {
        let qr = try await KugouMusicAPI.shared.qrKey()
        try Task.checkCancellation()
        qrImage = Self.makeQRImage(qr.url)
        status = "等待使用酷狗音乐扫码"
        var failures = 0
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(3))
            do {
                let state = try await KugouMusicAPI.shared.pollQR(key: qr.key)
                failures = 0
                switch state {
                case .waiting:
                    status = "等待使用酷狗音乐扫码"
                case .scanned:
                    status = "已扫码，请在酷狗音乐中确认"
                case .expired:
                    status = "二维码已过期，请刷新"
                    return
                case .error(let msg):
                    status = msg
                    return
                case .success(let credentials):
                    await complete(credentials: credentials)
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                if failures >= 15 { throw error }
            }
        }
    }

    private func loginQishui() async throws {
        let qr = try await qishuiAuth.qrCode()
        try Task.checkCancellation()
        qrImage = Self.makeQRImage(qr.scanURL.absoluteString)
        status = "等待使用汽水音乐扫码"
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(3))
            if qishuiAuth.isQRCodeExpired(token: qr.token) {
                status = "二维码已过期，请刷新"
                return
            }
            let state = try await qishuiAuth.pollQRCode(token: qr.token)
            try Task.checkCancellation()
            switch state {
            case .waiting:
                status = "等待使用汽水音乐扫码"
            case .scanned:
                status = "已扫码，请在汽水音乐中确认"
            case .processing:
                status = "正在完成登录，请稍候…"
            case .expired:
                status = "二维码已过期，请刷新"
                return
            case .confirmed(let credentials):
                await complete(credentials: credentials)
                return
            }
        }
    }

    private func loginBodian() async throws {
        let qr = try await BodianMusicAPI.shared.qrCode()
        try Task.checkCancellation()
        pendingBodianKey = qr.key
        qrImage = Self.makeQRImage(qr.scanURL.absoluteString)
        status = "等待使用波点音乐扫码"
        var failures = 0
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(3))
            do {
                let state = try await BodianMusicAPI.shared.pollQRCode(qr.key)
                failures = 0
                switch state {
                case .waiting:
                    status = "等待使用波点音乐扫码"
                case .scanned:
                    status = "已扫码，请在波点音乐中确认"
                case .expired:
                    pendingBodianKey = nil
                    status = "二维码已过期，请刷新"
                    return
                case .confirmed(let credentials):
                    pendingBodianKey = nil
                    await complete(credentials: credentials)
                    return
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures += 1
                if failures >= 15 { throw error }
            }
        }
    }

    private func complete(credentials: [String: String]) async {
        isSaving = true
        defer { isSaving = false }
        status = "正在保存登录状态…"
        do {
            try await ExtraPlatformAuthStore.shared.saveAndActivate(
                platform: platform,
                credentials: credentials
            )
            ToastCenter.shared.show("✓ \(platform.displayName)登录成功")
            onSuccess()
        } catch {
            if mode == .sms {
                smsError = error.localizedDescription
            } else {
                status = error.localizedDescription
            }
        }
    }

    private static func makeQRImage(_ text: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cg, size: NSSize(width: 200, height: 200))
        #else
        return UIImage(cgImage: cg)
        #endif
    }
}

private struct QishuiSecurityVerificationSheet: View {
    let webView: WKWebView
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("完成汽水音乐安全验证").font(.headline)
                Spacer()
                Button("取消", action: onCancel)
            }
            .padding()
            Divider()
            QishuiWebContainer(webView: webView)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }
}

#if os(macOS)
private struct QishuiWebContainer: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct QishuiWebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
