#if os(iOS)
import SwiftUI

struct MixSourceURL: Sendable {
    let url: URL
    var format: String? { url.pathExtension }
}
enum AutoMixMode: String, Sendable { case smart, fixed }
enum AutoMixFadeCurve: String, Sendable { case equalPower, smooth, linear }
enum AutoMixFallbackBehavior: String, Sendable { case crossfade, shortCrossfade, normal }
struct AutoMixConfiguration: Equatable, Sendable {
    let mode: AutoMixMode
    let transitionBars: Int
    let tailCutBars: Int
    let fixedDuration: TimeInterval
    /// 提前预加载下一首的秒数：留足解析音源+缓冲的时间，手动切歌也能直接用。
    static let preloadLeadTime: TimeInterval = 45
    let fadeCurve: AutoMixFadeCurve
    let tempoMatchingEnabled: Bool
    let maximumTempoAdjustmentPercent: Double
    let skipsQuietOpening: Bool
    let minimumAnalysisConfidence: Double
    let analyzesStreamingTracks: Bool
    let fallbackBehavior: AutoMixFallbackBehavior
}


extension AutoMixConfiguration {
    static var user: Self? {
        let d = UserDefaults.standard
        // 默认开启小量交叉淡化（像 Apple Music 的无感切歌）；用户显式关过才关。
        guard d.object(forKey: "mix.enabled") == nil || d.bool(forKey: "mix.enabled") else { return nil }
        func value(_ key: String, _ fallback: Double) -> Double {
            d.object(forKey: "mix." + key) == nil ? fallback : d.double(forKey: "mix." + key)
        }
        let mode = AutoMixMode(rawValue: d.string(forKey: "mix.mode") ?? "") ?? .fixed
        let seconds = value("seconds", 2)
        // 固定淡化 0 秒 = 只做无缝衔接（预加载下一首、曲终立即起播），不叠化。
        if mode == .fixed && seconds <= 0 { return nil }
        return Self(mode: mode,
            transitionBars: Int(value("bars", 8)), tailCutBars: Int(value("cut", 4)),
            fixedDuration: seconds,
            fadeCurve: AutoMixFadeCurve(rawValue: d.string(forKey: "mix.curve") ?? "") ?? .equalPower,
            tempoMatchingEnabled: value("tempo", 1) != 0, maximumTempoAdjustmentPercent: value("maxRate", 5),
            skipsQuietOpening: value("skip", 1) != 0, minimumAnalysisConfidence: value("confidence", 0.42),
            analyzesStreamingTracks: value("streams", 1) != 0,
            fallbackBehavior: AutoMixFallbackBehavior(rawValue: d.string(forKey: "mix.fallback") ?? "") ?? .crossfade)
    }
}

struct MobileMixSettings: View {
    @AppStorage("mix.enabled") var enabled = true
    @AppStorage("mix.mode") var mode = "fixed"
    @AppStorage("mix.bars") var bars = 8
    @AppStorage("mix.cut") var cut = 4
    @AppStorage("mix.seconds") var seconds = 2.0
    @AppStorage("mix.curve") var curve = "equalPower"
    @AppStorage("mix.tempo") var tempo = true
    @AppStorage("mix.maxRate") var maxRate = 5.0
    @AppStorage("mix.skip") var skip = true
    @AppStorage("mix.confidence") var confidence = 0.42
    @AppStorage("mix.streams") var streams = true
    @AppStorage("mix.fallback") var fallback = "crossfade"
    var body: some View {
        Group {
            if #available(iOS 17.0, *) {
                Form {
                    Section { basicControls } footer: { explanation }
                    if enabled && mode == "smart" {
                        Section("智能衔接") { smartControls }
                    }
                }
            } else {
                // iOS 16 单独使用普通滚动布局，避免导航转场时 Form 的动态行和长页脚参与自适应测量。
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        legacyGroup { basicControls }
                        explanation
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if enabled && mode == "smart" {
                            Text("智能衔接").font(.headline).padding(.top, 8)
                            legacyGroup { smartControls }
                        }
                    }
                    .padding()
                }
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
        .navigationTitle("自动混音")
    }

    private func legacyGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            content()
        }
        .pickerStyle(.menu)
        .toggleStyle(.switch)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var explanation: some View {
        Text("剩余 45 秒时自动缓冲下一首，拖动进度条同样生效。若下一首没有可用音源，则尝试下下首。开启混音后，在线分析可能额外消耗流量。单曲循环仅在最后一遍与下一首衔接时混音。无限循环或定时播完当前歌曲时不混音。")
    }

    @ViewBuilder private var basicControls: some View {
        Toggle("自动混音", isOn: $enabled)
            .onChange(of: enabled) { _ in PlayerService.shared.mixPreloadSettingChanged() }
        if enabled {
            Picker("模式", selection: $mode) {
                Text("智能混音").tag("smart")
                Text("固定淡化").tag("fixed")
            }
            Stepper(seconds <= 0 ? "淡化时长 关闭（无缝衔接）" : "淡化时长 \(Int(seconds)) 秒", value: $seconds, in: 0...12)
            Picker("淡化曲线", selection: $curve) {
                Text("等功率").tag("equalPower")
                Text("平滑").tag("smooth")
                Text("线性").tag("linear")
            }
        }
    }

    @ViewBuilder private var smartControls: some View {
        Picker("过渡小节", selection: $bars) {
            ForEach([4,8,16], id: \.self) { Text(String($0)).tag($0) }
        }
        Picker("尾奏裁切小节", selection: $cut) {
            ForEach([0,2,4,8], id: \.self) { Text(String($0)).tag($0) }
        }
        Toggle("节拍匹配", isOn: $tempo)
        if tempo { Stepper("最大变速 \(Int(maxRate))%", value: $maxRate, in: 1...8) }
        Toggle("跳过安静前奏", isOn: $skip)
        Toggle("分析在线播放曲目", isOn: $streams)
        Stepper("最低置信度 \(Int((confidence*100).rounded()))%", value: $confidence, in: 0.2...0.8, step: 0.02)
        Picker("分析失败时", selection: $fallback) {
            Text("固定淡化").tag("crossfade")
            Text("短淡化").tag("shortCrossfade")
            Text("正常切歌").tag("normal")
        }
    }
}
#endif
