import SwiftUI

/// 歌词颜色调色盘：亮色/深色各存一份，选完点「确认」才写回设置。
///
/// 顶部是 Hex 输入，中间是饱和度/明度方块 + 色相条，下面 R/G/B/A 四条滑杆，
/// 再往下是固定色板、常用色和「透明」。所有控件都改同一份 HSB(+alpha) 状态，
/// 由它反算 Hex，避免「输入框和滑杆各说各话」。
struct LyricColorPickerSheet: View {
    /// 这次要改的是哪一个颜色：单色歌词 / 流光起始 / 流光末尾。
    enum Target: Hashable, Identifiable {
        case lyric, flowFrom, flowTo
        var id: Self { self }
    }
    var target: Target = .lyric

    @Binding private var storedHex: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var hue: Double
    @State private var saturation: Double
    @State private var brightness: Double
    @State private var alpha: Double
    @State private var hexText: String
    @State private var hexFocused = false
    @State private var draggingSurface = false

    private static let swatches: [String] = [
        "#FFFFFF", "#F7CBD5", "#EF5DA8", "#5B2E9B", "#EF4B4B",
        "#E8EEFB", "#F6DCA8", "#3FB8C4", "#9B3FA8", "#F08A2E",
        "#CDEFD6", "#2F80ED", "#111111", "#2D51C4", "#F5C543",
        "#E7D3F5", "#6C4BE0", "#6B6B6B", "#2E7D32", "#63C463",
    ]

    private static let presets: [(String, String)] = [
        ("紫色", "#6C4BE0"),
        ("iMessage 蓝", "#2F80ED"),
        ("短信绿", "#34C759"),
        ("黑色", "#111111"),
        ("白色", "#FFFFFF"),
        ("透明", "#FFFFFF00"),
    ]

    init(target: Target, color: Binding<String>) {
        _storedHex = color
        self.target = target
        // 初值在 onAppear 里按当前外观读，这里只给一份中性值。
        _hue = State(initialValue: 0.33)
        _saturation = State(initialValue: 0.55)
        _brightness = State(initialValue: 0.92)
        _alpha = State(initialValue: 1)
        _hexText = State(initialValue: "#73EB94")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    hexCard
                    surfaceAndHue
                    channelSliders
                    currentColorRow
                    swatchSection
                    presetSection
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(background)
            .navigationTitle("颜色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                #if os(iOS)
                GlassToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
                #else
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                #endif
                ToolbarItem(placement: .principal) {
                    EmptyView()
                }
                ToolbarItem(placement: .confirmationAction) {
                    HStack(spacing: 10) {
                        Button("恢复默认") { restoreDefault() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        Button("确认") { commit() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .onAppear(perform: load)
        }
    }

    // MARK: - Hex

    private var hexCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hex").font(.headline)
            HStack(spacing: 12) {
                TextField("#RRGGBB", text: $hexText)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(surface, in: RoundedRectangle(cornerRadius: 12))
                    .onChange(of: hexText) { _ in applyHexText() }
                Circle().fill(currentColor).frame(width: 44, height: 44)
                    .overlay(Circle().strokeBorder(.black.opacity(0.08)))
            }
        }
        .padding(16)
        .background(surface, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: - 饱和度/明度方块 + 色相条

    private var surfaceAndHue: some View {
        HStack(alignment: .top, spacing: 14) {
            GeometryReader { geo in
                ZStack(alignment: .topTrailing) {
                    LinearGradient(colors: [.white, Color(hue: hue, saturation: 1, brightness: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    Circle()
                        .strokeBorder(.white, lineWidth: 2)
                        .background(Circle().fill(currentColor.opacity(1)))
                        .frame(width: 24, height: 24)
                        .offset(x: -(1 - saturation) * geo.size.width,
                                y: -(1 - brightness) * geo.size.height)
                        .shadow(radius: 2)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .contentShape(Rectangle())
                .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { value in
                    let x = min(max(0, value.location.x), geo.size.width)
                    let y = min(max(0, value.location.y), geo.size.height)
                    saturation = Double(x / max(1, geo.size.width))
                    brightness = 1 - Double(y / max(1, geo.size.height))
                    syncHex()
                })
            }
            .frame(height: 200)

            GeometryReader { geo in
                ZStack(alignment: .top) {
                    LinearGradient(colors: stride(from: 0.0, through: 1.0, by: 1.0 / 6.0).map {
                        Color(hue: $0, saturation: 1, brightness: 1)
                    }, startPoint: .top, endPoint: .bottom)
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(.white, lineWidth: 2)
                        .frame(width: 26, height: 10)
                        .offset(y: max(0, min(geo.size.height - 10, hue * geo.size.height - 5)))
                }
                .clipShape(Capsule())
                // 命中区左右各放 9pt：条子只有 26 宽，手指很难正好按上去。
                .contentShape(Rectangle().inset(by: -9))
                // 外面是 ScrollView，普通 gesture 会被滚动抢走，只剩按在边缘时才生效。
                .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { value in
                    hue = min(max(0, value.location.y / max(1, geo.size.height)), 1)
                    syncHex()
                })
            }
            .frame(width: 26, height: 200)
        }
        .padding(16)
        .background(surface, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: - R/G/B/A

    private var channelSliders: some View {
        VStack(spacing: 14) {
            channel("R", value: rgb.0, tint: .red) { setChannel(0, $0) }
            channel("G", value: rgb.1, tint: .green) { setChannel(1, $0) }
            channel("B", value: rgb.2, tint: .blue) { setChannel(2, $0) }
            channel("A", value: alpha, tint: .gray) { alpha = $0; syncHex() }
        }
        .padding(16)
        .background(surface, in: RoundedRectangle(cornerRadius: 18))
    }

    private func channel(_ title: String, value: Double, tint: Color,
                         onChange: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 14) {
            Text(title).font(.headline).frame(width: 18, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { onChange($0) }),
                   in: 0...1).tint(tint)
            Text("\(Int((value * 255).rounded()))")
                .font(.system(.body, design: .monospaced))
                .frame(width: 52, height: 34)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - 当前颜色

    private var currentColorRow: some View {
        HStack(spacing: 12) {
            Circle().fill(currentColor).frame(width: 30, height: 30)
                .overlay(Circle().strokeBorder(.black.opacity(0.08)))
            Text("当前颜色")
            Spacer()
            Text(hexText.uppercased())
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(surface, in: RoundedRectangle(cornerRadius: 18))
    }

    // MARK: - 色板 / 常用

    private var swatchSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("调色盘").font(.footnote).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 5), spacing: 14) {
                ForEach(Self.swatches, id: \.self) { hex in
                    Circle()
                        .fill(LyricColor.color(hex: hex) ?? .clear)
                        .frame(height: 44)
                        .overlay(Circle().strokeBorder(.black.opacity(0.06)))
                        .onTapGesture {
                            AppTouchFeedback.perform()
                            setHex(hex)
                        }
                }
            }
            .padding(16)
            .background(surface, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("常用").font(.footnote).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(Self.presets.enumerated()), id: \.offset) { index, item in
                    Button { setHex(item.1) } label: {
                        HStack(spacing: 12) {
                            Circle().fill(LyricColor.color(hex: item.1) ?? .clear)
                                .frame(width: 30, height: 30)
                                .overlay(Circle().strokeBorder(.black.opacity(0.06)))
                            Text(item.0).foregroundStyle(.primary)
                            Spacer()
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                    if index < Self.presets.count - 1 {
                        Divider().padding(.leading, 58)
                    }
                }
            }
            .background(surface, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    // MARK: - 状态

    /// 卡片底色：跟随系统分组背景，深色模式下才不会是「白底白字」。
    private var surface: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    /// 「跟随系统」的起点色：深色外观下给近白，浅色下给近黑。
    private var isDark: Bool { scheme == .dark }

    private var background: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var currentColor: Color {
        Color(hue: hue, saturation: saturation, brightness: brightness).opacity(alpha)
    }

    private var rgb: (Double, Double, Double) {
        LyricColor.rgbComponents(currentColor)
    }

    private func store(_ hex: String) { storedHex = hex }

    private func load() {
        let stored = storedHex
        let base = LyricColor.color(hex: stored) ?? LyricColor.seed(dark: isDark)
        apply(base, alpha: LyricColor.rgba(hex: stored)?.3 ?? 1)
    }

    private func apply(_ color: Color, alpha: Double) {
        let hsba = LyricColor.hsba(color)
        hue = hsba.h; saturation = hsba.s; brightness = hsba.b
        self.alpha = alpha
        syncHex()
    }

    private func applyHexText() {
        guard !hexFocused, let rgba = LyricColor.rgba(hex: hexText) else { return }
        apply(Color(.sRGB, red: rgba.0, green: rgba.1, blue: rgba.2), alpha: rgba.3)
        hexText = LyricColor.hex(currentColor)
    }

    private func syncHex() {
        hexText = LyricColor.hex(currentColor)
    }

    /// 改一条通道：先取当前 RGB，替换那一项，再回到 HSB。
    private func setChannel(_ index: Int, _ value: Double) {
        var (r, g, b) = rgb
        switch index {
        case 0: r = value
        case 1: g = value
        default: b = value
        }
        applyRGB(r, g, b)
    }

    private func applyRGB(_ r: Double, _ g: Double, _ b: Double) {
        let hsba = LyricColor.hsba(Color(.sRGB, red: r, green: g, blue: b, opacity: 1))
        // 灰色（无饱和度）时色相会掉到 0，保持当前色相，避免滑杆把颜色拒回红色。
        if hsba.s > 0.0001 { hue = hsba.h }
        saturation = hsba.s
        brightness = hsba.b
        syncHex()
    }

    private func setHex(_ hex: String) {
        guard let rgba = LyricColor.rgba(hex: hex) else { return }
        apply(Color(.sRGB, red: rgba.0, green: rgba.1, blue: rgba.2), alpha: rgba.3)
    }

    private func restoreDefault() {
        switch target {
        case .lyric: store("")
        case .flowFrom: store(SettingsManager.defaultFlowFrom)
        case .flowTo: store(SettingsManager.defaultFlowTo)
        }
        load()
    }

    private func commit() {
        var hex = LyricColor.hex(currentColor)
        if hex.isEmpty { hex = hexText.uppercased() }
        store(hex)
        dismiss()
    }
}
