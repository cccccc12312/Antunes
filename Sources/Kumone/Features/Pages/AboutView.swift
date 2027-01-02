import SwiftUI

/// 「关于」页：图标、名字、一句话介绍、作者与当前版本，尾部是移植说明与许可。
/// 对应安卓端 `openAbout()` 的那一页；两端保持同样的信息层级。
struct AboutView: View {
    @State private var showsDisclaimer = false
    @State private var showsSponsor = false
    #if os(iOS)
    @State private var showsUpdate = false
    #endif

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        guard let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty else {
            return short
        }
        return "\(short) (\(build))"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image("AboutIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
                    .padding(.top, 24)
                    .padding(.bottom, 14)

                Text("Antunes")
                    .font(.title3.weight(.semibold))
                Text("随心而听的第三方聚合音乐客户端")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                    .padding(.bottom, 20)

                VStack(spacing: 0) {
                    infoRow(icon: "person.crop.circle", title: "作者", value: "Anyu")
                    Divider().padding(.leading, 46)
                    infoRow(icon: "info.circle", title: "当前版本", value: version)
                    Divider().padding(.leading, 46)
                    #if os(iOS)
                    actionRow(icon: "arrow.down.circle", title: "检查更新") { showsUpdate = true }
                    Divider().padding(.leading, 46)
                    #endif
                    contactQQRow
                    Divider().padding(.leading, 46)
                    linkRow(icon: "bubble.left.and.bubble.right",
                            title: "交流群", value: "Telegram", url: AboutView.communityURL)
                    Divider().padding(.leading, 46)
                    linkRow(icon: "link", title: "仓库", value: "Anyu1014/Antunes", url: AboutView.repositoryURL)
                    Divider().padding(.leading, 46)
                    actionRow(icon: "heart.circle", title: "赞助") {
                        showsSponsor = true
                    }
                    Divider().padding(.leading, 46)
                    actionRow(icon: "exclamationmark.shield", title: "查看完整免责声明") {
                        showsDisclaimer = true
                    }
                }
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 6) {
                    Text("许可证：LGPL-3.0-only")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 22)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
        }
        .navigationTitle("关于")
        .compatInlineNavigationTitle()
        #if os(iOS)
        .sheet(isPresented: $showsUpdate) { MobileUpdateSheet() }
        #endif
        .sheet(isPresented: $showsDisclaimer) {
            DisclaimerView()
        }
        .sheet(isPresented: $showsSponsor) {
            SponsorSheetView()
        }
    }

    static let repositoryURL = URL(string: "https://github.com/Anyu1014/Antunes")!
    static let communityURL = URL(string: "https://t.me/+uQ0220lWShpjYTE1")!
    static let contactQQUIN = "2164206282"
    static let contactQQCardURL = URL(string: "mqqapi://card/show_pslcard?src_type=internal&version=1&uin=2164206282&card_type=person&source=sharecard")!
    static let contactQQWpaURL = URL(string: "mqq://im/chat?chat_type=wpa&uin=2164206282&version=1&src_type=web")!

    private var contactQQRow: some View {
        Button {
            openContactQQ()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.plus")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text("联系我")
                Spacer(minLength: 8)
                Text("QQ")
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openContactQQ() {
        #if os(iOS)
        UIApplication.shared.open(Self.contactQQCardURL, options: [:]) { opened in
            if !opened {
                UIApplication.shared.open(Self.contactQQWpaURL, options: [:]) { fallbackOpened in
                    if !fallbackOpened {
                        UIPasteboard.general.string = Self.contactQQUIN
                        Task { @MainActor in
                            ToastCenter.shared.show("未检测到 QQ，已复制 QQ 号：\(Self.contactQQUIN)")
                        }
                    }
                }
            }
        }
        #else
        Platform.open(Self.contactQQCardURL)
        #endif
    }

    private func actionRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(L(title))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func linkRow(icon: String, title: String, value: String, url: URL) -> some View {
        Button {
            Platform.open(url)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(L(title))
                Spacer(minLength: 8)
                Text(value)
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func infoRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(L(title))
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
    }
}

private struct SponsorSheetView: View {
    @Environment(\.dismiss) private var dismiss

    // 与仓库 docs/wechat-pay.svg、docs/alipay.svg 完全一致的 37×37 矢量路径。
    private static let wechatPath = "M2 2.5h7m2 0h1m3 0h1m2 0h1m1 0h4m4 0h7m-33 1h1m5 0h1m2 0h1m2 0h6m8 0h1m5 0h1m-33 1h1m1 0h3m1 0h1m1 0h4m1 0h1m1 0h1m3 0h3m1 0h2m1 0h1m1 0h3m1 0h1m-33 1h1m1 0h3m1 0h1m1 0h1m1 0h3m1 0h3m1 0h1m1 0h1m2 0h1m2 0h1m1 0h3m1 0h1m-33 1h1m1 0h3m1 0h1m1 0h3m1 0h1m2 0h1m1 0h6m3 0h1m1 0h3m1 0h1m-33 1h1m5 0h1m1 0h2m2 0h2m1 0h3m2 0h1m1 0h1m3 0h1m5 0h1m-33 1h7m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h7m-25 1h1m1 0h1m3 0h2m3 0h3m1 0h1m-24 1h1m1 0h5m2 0h1m1 0h1m1 0h3m5 0h2m1 0h1m1 0h5m-31 1h2m3 0h1m2 0h2m5 0h2m2 0h2m2 0h1m1 0h3m4 0h1m-33 1h1m1 0h1m1 0h1m1 0h2m3 0h1m3 0h2m1 0h1m1 0h2m3 0h1m1 0h2m1 0h2m-32 1h3m1 0h2m1 0h1m1 0h2m1 0h1m1 0h1m3 0h1m2 0h1m3 0h1m3 0h2m-31 1h1m2 0h4m3 0h2m3 0h1m2 0h1m1 0h1m1 0h1m1 0h2m2 0h2m2 0h1m-31 1h4m1 0h2m3 0h5m1 0h2m1 0h1m3 0h2m2 0h4m-33 1h1m1 0h1m1 0h1m1 0h1m1 0h3m1 0h3m5 0h1m6 0h1m3 0h1m-32 1h4m5 0h3m1 0h1m2 0h1m1 0h5m3 0h1m2 0h4m-32 1h1m1 0h2m1 0h1m2 0h1m4 0h1m1 0h2m2 0h1m1 0h1m2 0h1m1 0h2m1 0h2m-32 1h1m1 0h2m7 0h1m3 0h3m1 0h1m1 0h1m4 0h1m3 0h2m-32 1h1m2 0h4m1 0h2m2 0h2m1 0h3m7 0h1m2 0h1m1 0h2m-31 1h2m1 0h1m3 0h8m1 0h2m1 0h2m1 0h1m2 0h1m1 0h1m1 0h1m-31 1h2m1 0h1m2 0h2m3 0h1m3 0h2m3 0h1m1 0h2m1 0h1m2 0h2m1 0h1m-32 1h1m1 0h1m5 0h2m1 0h3m1 0h1m2 0h3m4 0h1m1 0h1m1 0h4m-33 1h1m1 0h1m3 0h2m2 0h3m1 0h5m1 0h1m1 0h1m2 0h1m1 0h1m2 0h2m-32 1h1m1 0h1m5 0h3m1 0h1m1 0h2m2 0h1m1 0h2m1 0h1m2 0h1m1 0h1m1 0h2m-32 1h1m2 0h1m2 0h1m1 0h1m2 0h1m1 0h5m1 0h4m1 0h6m1 0h1m-24 1h3m1 0h1m3 0h1m1 0h5m1 0h1m3 0h1m2 0h2m-33 1h7m4 0h2m1 0h3m1 0h1m3 0h3m1 0h1m1 0h1m-29 1h1m5 0h1m1 0h1m3 0h1m2 0h2m4 0h1m1 0h2m3 0h1m1 0h3m-33 1h1m1 0h3m1 0h1m1 0h2m3 0h1m1 0h1m2 0h1m3 0h1m1 0h5m2 0h1m-32 1h1m1 0h3m1 0h1m1 0h4m3 0h3m1 0h3m2 0h1m2 0h2m1 0h3m-33 1h1m1 0h3m1 0h1m1 0h2m1 0h1m2 0h1m2 0h2m1 0h3m1 0h4m1 0h1m-30 1h1m5 0h1m2 0h2m3 0h1m1 0h1m1 0h1m1 0h4m2 0h1m1 0h3m-31 1h7m1 0h1m1 0h4m2 0h1m2 0h2m1 0h1m1 0h1m3 0h1m2 0h1"
    private static let alipayPath = "M2 2.5h7m1 0h3m1 0h2m1 0h2m1 0h2m3 0h1m2 0h7m-33 1h1m5 0h1m2 0h1m1 0h1m3 0h2m3 0h3m1 0h1m1 0h1m5 0h1m-33 1h1m1 0h3m1 0h1m3 0h2m1 0h1m2 0h1m3 0h2m4 0h1m1 0h3m1 0h1m-33 1h1m1 0h3m1 0h1m3 0h4m1 0h1m2 0h2m2 0h3m1 0h1m1 0h3m1 0h1m-33 1h1m1 0h3m1 0h1m1 0h1m3 0h2m2 0h5m2 0h1m2 0h1m1 0h3m1 0h1m-33 1h1m5 0h1m1 0h1m1 0h1m1 0h6m3 0h1m4 0h1m5 0h1m-33 1h7m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h7m-22 1h3m7 0h2m1 0h1m-24 1h7m2 0h1m1 0h2m3 0h1m1 0h1m2 0h1m1 0h1m2 0h2m3 0h1m-33 1h1m1 0h1m1 0h1m3 0h1m6 0h1m2 0h6m2 0h2m1 0h4m-33 1h1m1 0h1m1 0h1m1 0h1m1 0h1m1 0h1m7 0h1m1 0h3m2 0h1m2 0h1m1 0h1m-31 1h3m2 0h1m3 0h1m3 0h2m1 0h1m1 0h4m2 0h1m3 0h3m-31 1h3m1 0h3m4 0h2m1 0h2m2 0h3m1 0h1m2 0h1m1 0h3m2 0h1m-33 1h1m1 0h2m4 0h1m4 0h1m4 0h2m1 0h4m1 0h1m3 0h3m-33 1h2m1 0h4m3 0h2m3 0h2m4 0h1m3 0h7m-32 1h1m1 0h1m1 0h2m7 0h1m2 0h1m1 0h1m1 0h2m1 0h5m2 0h1m-31 1h2m2 0h4m1 0h1m1 0h3m1 0h3m4 0h1m1 0h2m1 0h3m2 0h1m-33 1h1m1 0h1m1 0h2m1 0h3m2 0h1m1 0h1m3 0h4m1 0h1m1 0h3m1 0h4m-33 1h2m1 0h1m2 0h1m2 0h4m4 0h1m2 0h1m3 0h2m1 0h2m1 0h2m-30 1h1m2 0h1m1 0h3m1 0h5m1 0h1m1 0h1m1 0h1m1 0h1m1 0h8m-32 1h2m2 0h5m1 0h3m4 0h1m1 0h1m2 0h3m2 0h2m2 0h1m-33 1h2m2 0h2m1 0h4m2 0h3m3 0h1m1 0h3m2 0h2m1 0h2m1 0h1m-33 1h1m1 0h2m1 0h6m1 0h1m1 0h1m1 0h2m2 0h2m2 0h1m3 0h1m2 0h1m-32 1h1m1 0h2m3 0h2m1 0h1m1 0h6m1 0h1m1 0h2m1 0h2m1 0h1m2 0h2m-32 1h1m1 0h1m3 0h3m2 0h5m1 0h2m3 0h1m1 0h6m1 0h2m-25 1h5m1 0h1m4 0h4m1 0h1m3 0h1m1 0h1m1 0h1m-33 1h7m1 0h1m1 0h1m4 0h1m2 0h1m2 0h1m1 0h2m1 0h1m1 0h1m1 0h2m-32 1h1m5 0h1m1 0h3m1 0h1m6 0h3m2 0h1m3 0h3m1 0h1m-33 1h1m1 0h3m1 0h1m1 0h1m1 0h2m2 0h1m2 0h1m1 0h2m1 0h1m1 0h6m1 0h1m-32 1h1m1 0h3m1 0h1m1 0h3m2 0h1m1 0h3m1 0h2m4 0h1m2 0h1m3 0h1m-33 1h1m1 0h3m1 0h1m1 0h4m1 0h1m4 0h1m2 0h1m2 0h4m1 0h2m-31 1h1m5 0h1m1 0h4m1 0h3m4 0h4m2 0h1m1 0h1m1 0h1m-31 1h7m4 0h1m1 0h1m1 0h1m2 0h2m3 0h2m2 0h1m1 0h1m1 0h1"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Text("Antunes 开源免费。如果它对你有帮助，欢迎自愿捐赠，支持后续开发。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 6)

                    HStack(alignment: .top, spacing: 16) {
                        qrCard(title: "微信", path: Self.wechatPath, accent: Color(red: 0.03, green: 0.76, blue: 0.38))
                        qrCard(title: "支付宝", path: Self.alipayPath, accent: Color(red: 0.09, green: 0.47, blue: 1.0))
                    }
                }
                .padding(20)
            }
            .navigationTitle("赞助")
            .compatInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }

    private func qrCard(title: String, path: String, accent: Color) -> some View {
        VStack(spacing: 10) {
            SponsorQRCanvas(pathData: path)
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: 160)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(accent.opacity(0.22), lineWidth: 1)
                )
            Text(L(title))
                .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(14)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct SponsorQRCanvas: View {
    let pathData: String

    private var segments: [(x: CGFloat, y: CGFloat, w: CGFloat)] {
        var out: [(CGFloat, CGFloat, CGFloat)] = []
        let scanner = Scanner(string: pathData)
        scanner.charactersToBeSkipped = CharacterSet.whitespaces
        scanner.caseSensitive = true
        var cx: Double = 0, cy: Double = 0
        while !scanner.isAtEnd {
            guard let cmd = scanner.scanCharacter() else { break }
            switch cmd {
            case "M":
                if let x = scanner.scanDouble(), let y = scanner.scanDouble() {
                    cx = x; cy = y
                }
            case "m":
                if let dx = scanner.scanDouble(), let dy = scanner.scanDouble() {
                    cx += dx; cy += dy
                }
            case "h":
                if let len = scanner.scanDouble() {
                    out.append((CGFloat(cx), CGFloat(cy - 0.5), CGFloat(len)))
                    cx += len
                }
            default:
                break
            }
        }
        return out
    }

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            let unit = min(size.width, size.height) / 37.0
            let ox = (size.width - unit * 37.0) / 2
            let oy = (size.height - unit * 37.0) / 2
            var p = Path()
            for seg in segments {
                p.addRect(CGRect(x: ox + seg.x * unit, y: oy + seg.y * unit, width: seg.w * unit, height: unit))
            }
            ctx.fill(p, with: .color(.black))
        }
    }
}
