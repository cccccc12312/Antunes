import SwiftUI
import UniformTypeIdentifiers

/// 「歌词显示」：字号倍率 + 自定义字体。
///
/// 字号倍率存在 `SettingsManager.lyricsScale`，实际的排版缩放发生在 `LyricMainText`，
/// 也就是按字号重新排版而不是整体缩放，长句会重新折行、不溢出屏幕。
/// 字体只作用于歌词：导入的 ttf/otf 由 `LyricFont` 注册并保存，`LyricText` /
/// `RubyText` 取字体时优先用它，界面其它地方仍是系统字体。
@MainActor
protocol LyricEditing: ObservableObject {
    var lyricsScale: Double { get set }
    var lyricsAlignment: LyricsAlignment { get set }
    var lyricsFontName: String { get set }
    var lyricsColor: String { get set }
    var playerCustomInk: Bool { get set }
    var lyricsFlowEnabled: Bool { get set }
    var lyricsFlowFrom: String { get set }
    var lyricsFlowTo: String { get set }
    var showLyricsTimeLine: Bool { get set }
    var usesWhitePlayerLyrics: Bool { get }
    var lyricInk: Color? { get }
    var flowFromColor: Color { get }
    var flowToColor: Color { get }
}

extension SettingsManager: LyricEditing {}

@MainActor
final class AppleLyricStyle: LyricEditing {
    static let shared = AppleLyricStyle()
    @Published var lyricsScale: Double = UserDefaults.standard.object(forKey: "appleMusic.lyricsScale") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(lyricsScale, forKey: "appleMusic.lyricsScale") }
    }
    @Published var lyricsAlignment: LyricsAlignment = UserDefaults.standard.string(forKey: "appleMusic.lyricsAlignment").flatMap(LyricsAlignment.init(rawValue:)) ?? .left {
        didSet { UserDefaults.standard.set(lyricsAlignment.rawValue, forKey: "appleMusic.lyricsAlignment") }
    }
    @Published var lyricsFontName: String = UserDefaults.standard.object(forKey: "appleMusic.lyricsFontName") as? String ?? "" {
        didSet { UserDefaults.standard.set(lyricsFontName, forKey: "appleMusic.lyricsFontName") }
    }
    @Published var lyricsColor: String = UserDefaults.standard.object(forKey: "appleMusic.lyricsColor") as? String ?? "" {
        didSet { UserDefaults.standard.set(lyricsColor, forKey: "appleMusic.lyricsColor") }
    }
    @Published var playerCustomInk: Bool = UserDefaults.standard.object(forKey: "appleMusic.playerCustomInk") as? Bool ?? false {
        didSet { UserDefaults.standard.set(playerCustomInk, forKey: "appleMusic.playerCustomInk") }
    }
    @Published var lyricsFlowEnabled: Bool = UserDefaults.standard.object(forKey: "appleMusic.lyricsFlowEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(lyricsFlowEnabled, forKey: "appleMusic.lyricsFlowEnabled") }
    }
    @Published var lyricsFlowFrom: String = UserDefaults.standard.object(forKey: "appleMusic.lyricsFlowFrom") as? String ?? SettingsManager.defaultFlowFrom {
        didSet { UserDefaults.standard.set(lyricsFlowFrom, forKey: "appleMusic.lyricsFlowFrom") }
    }
    @Published var lyricsFlowTo: String = UserDefaults.standard.object(forKey: "appleMusic.lyricsFlowTo") as? String ?? SettingsManager.defaultFlowTo {
        didSet { UserDefaults.standard.set(lyricsFlowTo, forKey: "appleMusic.lyricsFlowTo") }
    }
    var showLyricsTimeLine: Bool {
        get { SettingsManager.shared.showLyricsTimeLine }
        set {
            objectWillChange.send()
            SettingsManager.shared.showLyricsTimeLine = newValue
        }
    }
    var usesWhitePlayerLyrics: Bool { !playerCustomInk }
    var lyricInk: Color? { LyricColor.color(hex: lyricsColor) }
    var flowFromColor: Color { LyricColor.color(hex: lyricsFlowFrom) ?? .orange }
    var flowToColor: Color { LyricColor.color(hex: lyricsFlowTo) ?? .purple }
    var flowRamp: LyricFlowRamp {
        LyricFlowRamp(from: LyricColor.rgba(hex: lyricsFlowFrom) ?? (1, 0.54, 0.36, 1),
                      to: LyricColor.rgba(hex: lyricsFlowTo) ?? (0.48, 0.38, 1, 1))
    }
}

struct LyricSizeSheet: View {
    @EnvironmentObject private var settings: SettingsManager
    var appleMusic = false

    var body: some View {
        if appleMusic {
            LyricEditor(settings: AppleLyricStyle.shared, appleMusic: true)
        } else {
            LyricEditor(settings: settings, appleMusic: false)
        }
    }
}

private struct LyricEditor<Style: LyricEditing>: View {
    @ObservedObject var settings: Style
    let appleMusic: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter = false
    @State private var activeColorTarget: LyricColorPickerSheet.Target?
    @State private var importError: String?

    private func colorBinding(for target: LyricColorPickerSheet.Target) -> Binding<String> {
        switch target {
        case .lyric: return $settings.lyricsColor
        case .flowFrom: return $settings.lyricsFlowFrom
        case .flowTo: return $settings.lyricsFlowTo
        }
    }

    private var percent: Int { Int((settings.lyricsScale * 100).rounded()) }

    /// 颜色那一行右侧的缩写：设了就是十六进制，没设就是「跟随系统」。
    private var colorSummary: String {
        settings.lyricsColor.isEmpty ? "跟随系统" : settings.lyricsColor.uppercased()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text("我遇见谁 会有怎样的对白")
                    .font(LyricFont.swiftUIFont(size: (appleMusic ? 36 : 27) * CGFloat(settings.lyricsScale), weight: .bold, rounded: false, appleMusic: appleMusic))
                    .environment(\.dynamicTypeSize, .large)
                    .foregroundStyle(settings.usesWhitePlayerLyrics ? Color.white : (settings.lyricInk ?? .primary))
                    .multilineTextAlignment(settings.lyricsAlignment.textAlignment)
                    .lineLimit(2)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: .infinity, alignment: settings.lyricsAlignment.frameAlignment)
                    .frame(minHeight: 76)
                    .background {
                        if settings.usesWhitePlayerLyrics {
                            RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.62))
                        }
                    }
                    .padding(.horizontal, 24)
                    .animation(.easeOut(duration: 0.12), value: settings.lyricsScale)
                    .animation(.easeOut(duration: 0.12), value: settings.lyricsFontName)

                HStack(spacing: 12) {
                    Text("A").font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Slider(value: $settings.lyricsScale, in: SettingsManager.lyricsScaleRange)
                        .accessibilityLabel("歌词显示")
                        .accessibilityValue(Text("\(percent)%"))
                    Text("A").font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)

                HStack {
                    Text("\(percent)%")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认") {
                        settings.lyricsScale = 1
                    }
                    .disabled(abs(settings.lyricsScale - 1) < 0.005)
                }
                .padding(.horizontal, 24)

                List {
                    Section("对齐") {
                        Picker("歌词对齐", selection: $settings.lyricsAlignment) {
                            ForEach(LyricsAlignment.allCases) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Section("显示") {
                        Toggle("歌词对应时间", isOn: $settings.showLyricsTimeLine)
                        Toggle(isOn: Binding(
                            get: { SettingsManager.shared.lyricsSimplified },
                            set: { SettingsManager.shared.lyricsSimplified = $0 }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("歌词转为简体")
                                Text("繁体中文歌词与翻译显示为简体，日语、韩语歌词保持原样")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section("字体") {
                        HStack {
                            Text("歌词字体")
                            Spacer()
                            Text(appleMusic ? (UserDefaults.standard.string(forKey: "appleMusic.fontDisplay") ?? "系统字体") : LyricFont.displayName)
                                .foregroundStyle(.secondary)
                        }
                        Button("导入字体文件…") { showImporter = true }
                        Button("恢复系统字体") {
                            LyricFont.clear(appleMusic: appleMusic)
                            settings.lyricsFontName = ""
                        }
                        .disabled(settings.lyricsFontName.isEmpty)
                    }
                    Section("颜色") {
                        #if os(iOS)
                        Toggle("使用自定义配色", isOn: $settings.playerCustomInk)
                        #endif
                        if !settings.usesWhitePlayerLyrics {
                            Button {
                                activeColorTarget = .lyric
                            } label: {
                                HStack {
                                    Text("歌词颜色")
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Circle()
                                        .fill(settings.lyricInk ?? .primary)
                                        .frame(width: 18, height: 18)
                                        .overlay(Circle().strokeBorder(.black.opacity(0.08)))
                                    Text(colorSummary)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Toggle(isOn: $settings.lyricsFlowEnabled) {
                                Text("流光字体")
                            }
                            if settings.lyricsFlowEnabled {
                                Button {
                                    activeColorTarget = .flowFrom
                                } label: {
                                    HStack {
                                        Text("起始颜色")
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Circle()
                                            .fill(settings.flowFromColor)
                                            .frame(width: 18, height: 18)
                                            .overlay(Circle().strokeBorder(.black.opacity(0.08)))
                                        Text(settings.lyricsFlowFrom.uppercased())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Button {
                                    activeColorTarget = .flowTo
                                } label: {
                                    HStack {
                                        Text("末尾颜色")
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Circle()
                                            .fill(settings.flowToColor)
                                            .frame(width: 18, height: 18)
                                            .overlay(Circle().strokeBorder(.black.opacity(0.08)))
                                        Text(settings.lyricsFlowTo.uppercased())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Button("恢复默认颜色") {
                                settings.lyricsColor = ""
                            }
                            .disabled(settings.lyricsColor.isEmpty)
                        }
                    }
                    Section {
                        Text("只作用于歌词与翻译行，界面其它地方保持系统字体。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.insetGrouped)
            }
            .padding(.top, 6)
            .navigationTitle("歌词显示")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            // 颜色调色盘：亮色/深色各存一份，确认后才写回。
            // 使用 .sheet(item:) 绑定目标，避免首次打开流光颜色时闭包捕获旧的 .lyric 目标。
            .sheet(item: $activeColorTarget) { target in
                LyricColorPickerSheet(target: target, color: colorBinding(for: target))
            }
            #if os(iOS)
            // 用 UIKit 的文档选择器：SwiftUI 的 .fileImporter 放在 sheet 里会卡在文件页不回调。
            .sheet(isPresented: $showImporter) {
                FontDocumentPicker(types: importTypes) { result in
                    showImporter = false
                    handleImport(result)
                }
            }
            #else
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: importTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    handleImport(.success(url))
                case .failure(let error):
                    handleImport(.failure(error))
                }
            }
            #endif
            .alert("字体导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
        #if os(iOS)
        .presentationDetents([.height(460), .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    /// 导入结果统一在这里收口：取消不算错误，其它错误弹窗。
    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let imported = try LyricFont.importFont(from: url, appleMusic: appleMusic)
                UserDefaults.standard.set(imported.displayName, forKey: appleMusic ? "appleMusic.fontDisplay" : SettingsManager.Keys.lyricsFontDisplayName)
                settings.lyricsFontName = imported.postScriptName
            } catch {
                importError = error.localizedDescription
            }
        case .failure(let error):
            if error is CancellationError { return }
            importError = error.localizedDescription
        }
    }

    /// `.font` 在部分系统上只认已安装字体，这里把常见字体格式都放开，
    /// 真伪交给 `LyricFont.importFont` 用 CoreText 判断。
    private var importTypes: [UTType] {
        var types: [UTType] = [.font, .data]
        for identifier in ["public.truetype-font", "public.opentype-font", "public.truetype-ttf-font",
                           "public.truetype-otf-font", "public.truetype-collection-font",
                           "com.microsoft.truetype", "com.apple.truetype"] {
            if let type = UTType(identifier) { types.append(type) }
        }
        return types
    }
}

/// 滑动歌词时显示的基准线：左侧播放跳转按钮 + 中间细线 + 右侧当前行时间戳（如 00:37）。
struct LyricsScrubTimeGuide: View {
    let time: TimeInterval
    var tint: Color = .white
    let onPlay: () -> Void

    private var formattedTime: String {
        let clamped = max(0, Int(time.rounded(.down)))
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlay) {
                Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint.opacity(0.9))
                    .frame(width: 28, height: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("跳转到 \(formattedTime) 播放")

            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [tint.opacity(0.28), tint.opacity(0.12), tint.opacity(0.28)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 0.75)
                .allowsHitTesting(false)

            Text(formattedTime)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(tint.opacity(0.75))
                .allowsHitTesting(false)
        }
        .frame(height: 32)
    }
}
