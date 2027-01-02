import SwiftUI

// MARK: - Scrubber (white-on-dark variant)

struct NowPlayingScrubber: View {
    var trackHeight: CGFloat = 4

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var account = AccountStore.shared
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var playbackSources = PlaybackSources.shared
    @ObservedObject private var customSourceStore = CustomSourceStore.shared

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var showCustomQuality = false
    @State private var customQualityLoading = false
    @State private var customQualityRefreshFailed = false
    @State private var customQualityResultKey: String?
    @State private var availableCustomQualities: [CustomSourceResolver.MenuOption] = []

    var body: some View {
        VStack(spacing: 5) {
            NowPlayingSeekControl(isDragging: $isDragging, dragProgress: $dragProgress, trackHeight: trackHeight)

            HStack {
                NowPlayingElapsedTime(isDragging: isDragging, dragProgress: dragProgress)
                Spacer()
                Text(Formatters.duration(player.duration))
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
            // 进度条正中间那颗音质胶囊：显示正在播的实际档位，点开可换档。
            .overlay { qualityPicker }
        }
    }

    private static func musicPlatform(forLXKey key: String?) -> MusicPlatform? {
        switch key?.lowercased() {
        case "wy": return .netease
        case "tx": return .qq
        case "kg": return .kugou
        case "kw": return .bodian
        default: return nil
        }
    }

    private static func lxKey(for platform: MusicPlatform) -> String? {
        switch platform {
        case .netease: return "wy"
        case .qq: return "tx"
        case .kugou: return "kg"
        case .bodian: return "kw"
        case .qishui, .spotify, .appleMusic: return nil
        }
    }

    /// 自定义音源能给的档位：QQ / 酷狗有母带级，其余按官方档位。
    private static func customSourceAllOptions(for platform: MusicPlatform) -> [(quality: AudioQuality, label: String)] {
        let tiers: [AudioQuality]
        switch platform {
        case .qq, .kugou: tiers = AudioQuality.allCases.filter { $0 != .higher }
        default: tiers = AudioQuality.choices(for: platform)
        }
        return tiers.map { ($0, $0.title(for: platform)) }
    }

    private static func options(forPlatform platform: MusicPlatform) -> [(quality: AudioQuality, label: String)] {
        AudioQuality.choices(for: platform).map { ($0, $0.title(for: platform)) }
    }

    private func customSourceOptions(scriptName: String?, platform: MusicPlatform) -> [(quality: AudioQuality, label: String)] {
        let enabled = customSourceStore.enabledSources
        let matched = scriptName.flatMap { name in
            let exact = enabled.filter { $0.name == name }
            return exact.isEmpty ? nil : exact
        } ?? enabled
        let preferredKey = Self.lxKey(for: platform)
        var supported = Set<AudioQuality>()
        for source in matched {
            if let caps = source.capabilities {
                if let key = preferredKey, let tokens = caps[key], !tokens.isEmpty {
                    for tok in tokens {
                        supported.insert(CustomSourceResolver.quality(forToken: tok))
                    }
                }
            }
        }
        if supported.isEmpty {
            for source in matched {
                if let caps = source.capabilities {
                    for tokens in caps.values {
                        for tok in tokens {
                            supported.insert(CustomSourceResolver.quality(forToken: tok))
                        }
                    }
                }
            }
        }
        let all = Self.customSourceAllOptions(for: platform)
        if supported.isEmpty { return all }
        let filtered = all.filter { supported.contains($0.quality) }
        return filtered.isEmpty ? all : filtered
    }

    private var activeQualityContext: (header: String, options: [(quality: AudioQuality, label: String)]) {
        let mode = playbackSources.mode
        #if os(iOS)
        if player.playingOffline {
            return (String(localized: "本地下载 · 播放来源：\(mode.title)", bundle: AppLanguage.bundle), Self.options(forPlatform: Theme.activePlatform))
        }
        if let tag = player.borrowedPlatform {
            switch tag {
            case "网易云": return (String(localized: "播放来源：\(mode.title) · \(MusicPlatform.netease.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: .netease))
            case "QQ音乐": return (String(localized: "播放来源：\(mode.title) · \(MusicPlatform.qq.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: .qq))
            case "酷狗": return (String(localized: "播放来源：\(mode.title) · \(MusicPlatform.kugou.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: .kugou))
            case "汽水": return (String(localized: "播放来源：\(mode.title) · \(MusicPlatform.qishui.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: .qishui))
            case "波点": return (String(localized: "播放来源：\(mode.title) · \(MusicPlatform.bodian.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: .bodian))
            case "Spotify": return (String(localized: "播放来源：\(mode.title) · Spotify", bundle: AppLanguage.bundle), Self.options(forPlatform: .spotify))
            case "Apple Music", "Apple": return (String(localized: "播放来源：\(mode.title) · Apple Music", bundle: AppLanguage.bundle), Self.options(forPlatform: .appleMusic))
            default:
                let effPlatform = Self.musicPlatform(forLXKey: player.customSourcePlatform) ?? Theme.activePlatform
                return (String(localized: "播放来源：\(mode.title) · \(tag)", bundle: AppLanguage.bundle), customSourceOptions(scriptName: tag, platform: effPlatform))
            }
        }
        #endif
        if mode == .custom {
            let first = customSourceStore.enabledSources.first?.name
            // 自定义音源背后接的平台优先，其次是激活平台：菜单里按那个平台的官方叫法取名。
            let effPlatform = customSourceStore.enabledSources
                .flatMap { ($0.capabilities ?? [:]).keys }
                .compactMap { MusicPlatform(lxKey: $0) }
                .first ?? Theme.activePlatform
            let header = first.map { String(localized: "播放来源：自定义音源 · \($0)", bundle: AppLanguage.bundle) } ?? String(localized: "播放来源：自定义音源", bundle: AppLanguage.bundle)
            return (header, customSourceOptions(scriptName: nil, platform: effPlatform))
        }
        return (String(localized: "播放来源：\(mode.title) · \(Theme.activePlatform.displayName)", bundle: AppLanguage.bundle), Self.options(forPlatform: Theme.activePlatform))
    }

    private var servedQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var currentQualityName: String {
        let served = servedQuality
        // 自定义音源使用音源自己的统一音质标识，官方音源使用各平台官方叫法。
        let platform: MusicPlatform?
        #if os(iOS)
        platform = player.qualityPlatform
        let isCustomStream = !player.playingOffline && player.customSourcePlatform != nil
        #else
        platform = Theme.activePlatform
        let isCustomStream = false
        #endif
        let title = served.map {
            isCustomStream ? AudioQualityOption.unifiedTitle(quality: $0) : $0.title(for: platform)
        }
        #if os(iOS)
        if player.playingOffline { return title.map { String(localized: "本地 \($0)", bundle: AppLanguage.bundle) } ?? String(localized: "本地", bundle: AppLanguage.bundle) }
        #endif
        if let title { return title }
        return player.isBuffering ? String(localized: "正在获取音质…", bundle: AppLanguage.bundle) : String(localized: "音质未知", bundle: AppLanguage.bundle)
    }

    private var usesCustomQuality: Bool {
        #if os(iOS)
        if player.playingOffline { return false }
        if player.customSourcePlatform != nil { return true }
        #endif
        return playbackSources.mode == .custom
    }

    private var qualityBadge: some View {
        HStack(spacing: 4) {
            Group {
                if servedQuality == .jyeffect || servedQuality == .sky {
                    SurroundQualityShape().fill()
                } else {
                    AppleMusicLosslessWaveIcon()
                }
            }
            .frame(width: 14, height: 10)
            .accessibilityHidden(true)
            Text(currentQualityName).font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.72))
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(.white.opacity(0.12), in: Capsule())
    }

    private func customQualityCacheKey(_ track: Track) -> String {
        let scope = account.offlineScope ?? "pending-account"
        let platform = track.platformSong?.source.rawValue ?? (QQMusicAuth.shared.trackMeta(for: track.id) == nil ? "netease" : "qq")
        let sources = customSourceStore.enabledSources.map { "\($0.id):\($0.importedAt.timeIntervalSince1970)" }
        return Data(([scope, platform, String(track.id)] + sources).joined(separator: "\0").utf8).md5Hex()
    }

    @ViewBuilder
    private var qualityPicker: some View {
        if usesCustomQuality {
            Button { showCustomQuality = true } label: { qualityBadge }
                .disabled(player.currentTrack == nil)
                .accessibilityLabel("音质")
                .accessibilityValue(currentQualityName)
                .sheet(isPresented: $showCustomQuality) {
                    let key = player.currentTrack.map(customQualityCacheKey)
                    let cacheable = account.offlineScope != nil
                    let cache = CustomSourceQualityMenuCache.shared
                    let isCurrent = key != nil && customQualityResultKey == key
                    let rows = isCurrent ? availableCustomQualities : (cacheable ? key.map { cache.rows(for: $0) } ?? [] : [])
                    let refreshing = key != nil && (!isCurrent || customQualityLoading)
                    let status = refreshing ? (rows.isEmpty ? "正在查询可用音质…" : "正在更新音质…")
                        : rows.isEmpty ? "未查询到可用音质，请检查音源或稍后重试。"
                        : customQualityRefreshFailed ? "未能更新，显示上次验证结果。"
                        : "\(rows.count) 个可用音质"
                    // 某个音源自身失败（常见是 API Key 当日配额用尽）时，行里只会“少几个档位”，
                    // 所以把失败原因直接标在面板里，别让人误以为是歌或网络的问题。
                    let problems = customSourceStore.enabledSources.compactMap { source -> (id: String, name: String, message: String)? in
                        if let message = customSourceStore.playbackFailures[source.id] { return (source.id, source.name, message) }
                        if case .failed(let message) = customSourceStore.latencies[source.id] { return (source.id, source.name, message) }
                        if case .failed(let message) = customSourceStore.statuses[source.id] ?? .idle { return (source.id, source.name, message) }
                        return nil
                    }
                    VStack(spacing: 0) {
                        HStack {
                            Text("音质").font(.headline).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("完成") { showCustomQuality = false }
                        }
                        .padding(.top, 22)
                        .padding(.bottom, 10)
                        .padding(.horizontal, 20)

                        HStack(spacing: 8) {
                            if refreshing { ProgressView().controlSize(.small).accessibilityHidden(true) }
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 10)

                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                Text(activeQualityContext.header)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                #if os(iOS)
                                if !player.isBuffering, let source = player.customSourcePlatform,
                                   let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
                                    let platform = ["wy": "网易云音乐", "tx": "QQ 音乐", "kg": "酷狗音乐", "kw": "酷我音乐", "mg": "咪咕音乐", "qs": "汽水音乐", "qsvip": "汽水音乐"][source] ?? source
                                    Text("当前播放：\(platform) • \(AudioQualityOption.unifiedTitle(quality: served))")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                #endif
                                ForEach(rows) { item in
                                    customQualityRow(item)
                                }
                                if !problems.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(problems, id: \.id) { item in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text("\(item.name)：检测失败")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.orange)
                                                Text(item.message)
                                                    .font(.caption)
                                                    .foregroundStyle(.orange.opacity(0.9))
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.top, 4)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 28)
                        }
                        .scrollIndicators(.hidden)
                    }
                    .presentationDetents([.fraction(0.78), .large])
                    .presentationDragIndicator(.visible)
                    .task(id: key) {
                        guard let track = player.currentTrack, let key else { return }
                        let continuing = cacheable && customQualityResultKey == key && customQualityLoading
                        customQualityResultKey = key
                        customQualityRefreshFailed = false
                        customQualityLoading = !cacheable || cache.needsRefresh(key)
                        if !continuing || !customQualityLoading {
                            availableCustomQualities = cacheable ? cache.rows(for: key) : []
                            if customQualityLoading {
                                for index in availableCustomQualities.indices { availableCustomQualities[index].previous = true }
                            }
                        }
                        guard customQualityLoading else { return }
                        let load: @MainActor () async -> [CustomSourceResolver.MenuOption] = {
                            let found = await CustomSourceResolver.qualityMenu(track: track) { row in
                                guard showCustomQuality, customQualityResultKey == key, player.currentTrack == track,
                                      customQualityCacheKey(track) == key else { return }
                                if let index = availableCustomQualities.firstIndex(where: {
                                    $0.sourceID == row.sourceID && $0.platform == row.platform && $0.requestedTier == row.requestedTier
                                }) {
                                    let old = availableCustomQualities[index]
                                    if old.previous == true || (row.quality == row.requestedTier && old.quality != old.requestedTier) {
                                        availableCustomQualities[index] = row
                                    }
                                } else {
                                    availableCustomQualities.append(row)
                                }
                            }
                            guard customQualityCacheKey(track) == key else { return [] }
                            return found
                        }
                        let refreshed = cacheable ? await cache.refresh(key, load: load) : await load()
                        guard !Task.isCancelled, player.currentTrack == track, customQualityCacheKey(track) == key else { return }
                        if !refreshed.isEmpty { availableCustomQualities = refreshed }
                        customQualityRefreshFailed = availableCustomQualities.allSatisfy { $0.previous == true }
                        customQualityLoading = false
                    }
                }
        } else {
            let ctx = activeQualityContext
            let checked = player.servedQuality.flatMap(AudioQuality.init(rawValue:))
            Menu {
                Section(ctx.header) {
                    ForEach(ctx.options, id: \.quality) { item in
                        Button {
                            #if os(iOS)
                            player.reloadCurrentTrackForQualityChange(quality: item.quality)
                            #else
                            guard settings.audioQuality != item.quality else { return }
                            settings.audioQuality = item.quality
                            player.reloadCurrentTrackForQualityChange()
                            #endif
                        } label: {
                            if checked == item.quality { Label(item.label, systemImage: "checkmark") }
                            else { Text(item.label) }
                        }
                    }
                    if player.servedQuality != nil { Text("实际播放：\(currentQualityName)") }
                }
            } label: { qualityBadge }
            .menuIndicator(.hidden)
            .disabled(player.currentTrack == nil)
            .accessibilityLabel("音质")
            .accessibilityValue(currentQualityName)
        }
    }

    private func customQualityRow(_ item: CustomSourceResolver.MenuOption) -> some View {
        let label = AudioQualityOption.unifiedTitle(quality: item.requestedTier)
        let name = ["wy": "网易云音乐", "tx": "QQ 音乐", "kg": "酷狗音乐", "kw": "酷我音乐", "mg": "咪咕音乐"][item.platform] ?? item.platform
        let kbpsText: String? = item.bitrateKbps.flatMap { kbps -> String? in
            guard kbps > 0 else { return nil }
            let rounded = kbps.rounded()
            return abs(rounded - kbps) < 0.05 || kbps >= 100 ? String(format: "%.0f kbps", rounded) : String(format: "%.1f kbps", kbps)
        }
        let detail = [item.format,
                      kbpsText,
                      item.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) },
                      item.previous == true ? "上次验证" : nil].compactMap { $0 }.joined(separator: " · ")
        return Button {
            #if os(iOS)
            player.switchToCustomSource(item)
            #else
            settings.audioQuality = item.requestedTier
            player.reloadCurrentTrackForQualityChange()
            #endif
            showCustomQuality = false
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(name) • \(label)")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                if !item.sourceName.isEmpty {
                    Text(item.sourceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name) • \(label)")
    }

}

/// 两侧平直、弧面相对的环绕声标记。
private struct SurroundQualityShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = min(rect.height / 2, rect.width * 0.38)
        for side: CGFloat in [-1, 1] {
            let outer = rect.midX + side * rect.width / 2
            let center = rect.midX + side * (radius + rect.width * 0.05)
            path.move(to: CGPoint(x: outer, y: rect.minY))
            path.addLine(to: CGPoint(x: center, y: rect.minY))
            path.addArc(center: CGPoint(x: center, y: rect.midY), radius: radius,
                        startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: side > 0)
            path.addLine(to: CGPoint(x: outer, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

/// 两种播放器共用的三条交错波形。
private struct AppleMusicLosslessWaveIcon: View {
    var body: some View {
        AppleMusicLosslessWaveShape()
            .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
    }
}

private struct AppleMusicLosslessWaveShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let midY = rect.midY
        let amp = h * 0.44
        let waveWidth = w * 0.62
        let offsets: [CGFloat] = [0, (w - waveWidth) * 0.5, w - waveWidth]
        var path = Path()
        for ox in offsets {
            let x0 = rect.minX + ox
            let xMid = x0 + waveWidth * 0.5
            let xEnd = x0 + waveWidth
            let ctrl = waveWidth * 0.16
            path.move(to: CGPoint(x: x0, y: midY))
            path.addCurve(
                to: CGPoint(x: xMid, y: midY),
                control1: CGPoint(x: x0 + ctrl, y: midY - amp * 1.35),
                control2: CGPoint(x: xMid - ctrl, y: midY - amp * 1.35)
            )
            path.addCurve(
                to: CGPoint(x: xEnd, y: midY),
                control1: CGPoint(x: xMid + ctrl, y: midY + amp * 1.35),
                control2: CGPoint(x: xEnd - ctrl, y: midY + amp * 1.35)
            )
        }
        return path
    }
}

private struct NowPlayingSeekControl: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var clock = PlayerService.shared.clock
    @Binding var isDragging: Bool
    @Binding var dragProgress: Double
    var trackHeight: CGFloat = 4
    @State private var isHovering = false
    @State private var snappedChorusIndex: Int?

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        let value = isDragging ? dragProgress : clock.progress
        return min(max(value / player.duration, 0), 1)
    }

    private struct NormalizedChorus: Identifiable {
        let id: Int
        let startTime: TimeInterval
        let startFraction: Double
        let endFraction: Double
    }

    private var chorusEntries: [NormalizedChorus] {
        guard settings.chorusDisplayMode != .off, player.duration > 0 else { return [] }
        return player.chorusSegments.enumerated().compactMap { index, seg in
            let s = min(max(seg.startTime / player.duration, 0), 1)
            let e = min(max(seg.endTime / player.duration, 0), 1)
            guard e > s else { return nil }
            return NormalizedChorus(id: index, startTime: seg.startTime, startFraction: s, endFraction: e)
        }
    }

    private func resolvedProgress(atX x: CGFloat, width: CGFloat) -> (time: TimeInterval, snappedIndex: Int?) {
        let clampedX = min(max(x, 0), max(width, 1))
        let rawFraction = Double(clampedX / max(width, 1))
        let entries = chorusEntries
        if !entries.isEmpty {
            let snapRadius = max(12.0, Double(width) * 0.025)
            var best: (index: Int, time: TimeInterval, dist: Double)?
            for entry in entries {
                let markerX = entry.startFraction * Double(width)
                let dist = abs(Double(clampedX) - markerX)
                if dist <= snapRadius && (best == nil || dist < best!.dist) {
                    best = (entry.id, entry.startTime, dist)
                }
            }
            if let best {
                return (best.time, best.index)
            }
        }
        return (rawFraction * player.duration, nil)
    }

    var body: some View {
        let mode = settings.chorusDisplayMode
        let entries = chorusEntries
        let markerDiameter = max(trackHeight + 2.5, 6.5)
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.25))
                    .frame(height: trackHeight)
                if mode == .region {
                    ForEach(entries) { entry in
                        let startX = width * entry.startFraction
                        let segWidth = max(trackHeight, width * (entry.endFraction - entry.startFraction))
                        Capsule()
                            .fill(.white.opacity(0.46))
                            .frame(width: segWidth, height: trackHeight)
                            .offset(x: startX)
                    }
                }
                Capsule()
                    .fill(.white)
                    .frame(width: fraction > 0 ? max(trackHeight, width * fraction) : 0, height: trackHeight)
                if mode == .marker || mode == .region {
                    ForEach(entries) { entry in
                        let isSnapped = isDragging && snappedChorusIndex == entry.id
                        let size = mode == .marker
                            ? (isSnapped ? markerDiameter + 2 : markerDiameter)
                            : (isSnapped ? markerDiameter + 1 : max(trackHeight + 1, 5))
                        Circle()
                            .fill(.white.opacity(isSnapped ? 1 : (mode == .marker ? 0.92 : 0.88)))
                            .frame(width: size, height: size)
                            .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                            .offset(x: width * entry.startFraction - size / 2)
                    }
                }
                Circle()
                    .fill(.white)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                    .offset(x: width * fraction - thumbDiameter / 2)
                    .opacity(isHovering || isDragging ? 1 : 0)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard player.duration > 0 else { return }
                        isDragging = true
                        player.isScrubbing = true
                        let hasDragged = hypot(value.translation.width, value.translation.height) > 6
                        if hasDragged {
                            snappedChorusIndex = nil
                            let clampedX = min(max(value.location.x, 0), max(width, 1))
                            dragProgress = Double(clampedX / max(width, 1)) * player.duration
                        } else {
                            let resolved = resolvedProgress(atX: value.location.x, width: width)
                            if let idx = resolved.snappedIndex, idx != snappedChorusIndex {
                                AppTouchFeedback.perform()
                            }
                            snappedChorusIndex = resolved.snappedIndex
                            dragProgress = resolved.time
                        }
                    }
                    .onEnded { value in
                        let hasDragged = hypot(value.translation.width, value.translation.height) > 6
                        let finalTime: TimeInterval
                        if player.duration > 0 {
                            if hasDragged {
                                let clampedX = min(max(value.location.x, 0), max(width, 1))
                                finalTime = Double(clampedX / max(width, 1)) * player.duration
                            } else {
                                finalTime = resolvedProgress(atX: value.location.x, width: width).time
                            }
                        } else {
                            finalTime = dragProgress
                        }
                        if isDragging && player.duration > 0 { AppTouchFeedback.perform() }
                        player.seek(to: finalTime)
                        isDragging = false
                        player.isScrubbing = false
                        snappedChorusIndex = nil
                    }
            )
        }
        .frame(height: max(14, trackHeight + 10))
        .onHover { hovering in
            withAnimation(AppAnimation.quick) { isHovering = hovering }
        }
    }

    private var thumbDiameter: CGFloat {
        isDragging ? 13 : (isHovering ? 11 : 9)
    }
}

private struct NowPlayingElapsedTime: View {
    @ObservedObject private var clock = PlayerService.shared.clock
    let isDragging: Bool
    let dragProgress: Double

    var body: some View {
        Text(Formatters.duration(isDragging ? dragProgress : clock.progress))
    }
}

// MARK: - Mini lyrics (compact now-playing)

/// Three synced lyric lines (previous / current / next) filling the gap
/// between the track meta and the transport controls on compact layouts.
/// Tapping opens the full lyrics page.
struct MiniLyricsView: View {
    @Environment(\.playerBackdropInk) private var backdropInk
    private var annotationInk: Color {
        backdropInk ?? .white
    }
    var isVisible = true
    let onOpen: () -> Void

    #if os(iOS)
    @EnvironmentObject private var settings: SettingsManager
    #endif

    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor

    private static let slotHeight: CGFloat = 32

    private var anchorIndex: Int {
        lyricsCursor.activeIndex ?? -1
    }

    var body: some View {
        #if os(iOS)
        let _ = settings.lyricsFontName
        #endif
        let all = player.lyrics?.lines ?? []
        let anchor = anchorIndex
        let from = max(0, anchor - 2)
        let to = min(all.count - 1, anchor + 2)
        let windowIndices = (from <= to && !all.isEmpty) ? Array(from...to) : []
        Group {
            if !windowIndices.isEmpty {
                ZStack {
                    ForEach(windowIndices, id: \.self) { idx in
                        let offsetSteps = idx - anchor
                        let emphasized = idx == anchor
                        line(all[idx], emphasized: emphasized)
                            .frame(height: Self.slotHeight)
                            .scaleEffect(emphasized ? 1.0 : 0.86)
                            .opacity(abs(offsetSteps) <= 1 ? 1 : 0)
                            .offset(y: CGFloat(offsetSteps) * Self.slotHeight)
                    }
                }
                .frame(height: Self.slotHeight * 3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture {
                    AppTouchFeedback.perform()
                    onOpen()
                }
                .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.38), value: anchor)
            } else {
                Color.clear
            }
        }
        .environment(\.dynamicTypeSize, .large)
    }

    /// 横屏精简歌词只有三行，流光就按整条色带铺：上一行的头一个字取起始色、
    /// 下一行的最后一个字取末尾色，中间三行都在色带上。
    private var miniFlow: LyricFlowSlice? {
        settings.playerFlowInk ? LyricFlowSlice(ramp: settings.flowRamp, start: 0, end: 1) : nil
    }

    private func line(_ line: LyricLine, emphasized: Bool) -> some View {
        Group {
            #if os(iOS)
            if isVisible, !line.text.isEmpty,
               settings.verbatimLyrics, line.words?.isEmpty == false {
                LyricMainText(
                    line: line, isActive: emphasized, size: 17, weight: emphasized ? .bold : .medium,
                    verbatim: settings.verbatimLyrics, inactiveOpacity: backdropInk == nil ? 0.45 : 0.28,
                    alignment: .center, singleLine: true, highlightColor: backdropInk ?? .white,
                    flow: nil, followsLyricsScale: false, followsCustomColor: false
                )
            } else {
                plainLine(line, emphasized: emphasized)
            }
            #else
            plainLine(line, emphasized: emphasized)
            #endif
        }
        .padding(.horizontal, 28)
    }

    private func plainLine(_ line: LyricLine?, emphasized: Bool) -> some View {
        Text(line?.text.isEmpty == false ? line!.text : " ")
            .font(LyricFont.swiftUIFont(size: 17, weight: emphasized ? .bold : .medium, rounded: false))
            .foregroundStyle(annotationInk.opacity(emphasized ? 1 : (backdropInk == nil ? 0.45 : 0.28)))
            .lineLimit(1)
            .multilineTextAlignment(.center)
    }
}

struct PlaybackSourceMenu: View {
    @ObservedObject private var playbackSources = PlaybackSources.shared
    @EnvironmentObject private var player: PlayerService

    var body: some View {
        PlayerSubmenu {
            ForEach(PlaybackSources.Mode.allCases, id: \.rawValue) { mode in
                Button {
                    guard playbackSources.mode != mode else { return }
                    playbackSources.setMode(mode)
                    player.reloadCurrentTrackForSourceChange()
                    ToastCenter.shared.show("播放来源已切换为：\(mode.title)")
                } label: {
                    if playbackSources.mode == mode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Text(mode.title)
                    }
                }
            }
        } label: {
            Label("播放来源", systemImage: "antenna.radiowaves.left.and.right")
        }
    }
}

#if os(iOS)
/// Each quarter runs between the midpoints of two rounded corners.
private struct CoverPerimeter: Shape {
    let radius: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.width / 2)
        var path = Path()
        let centers = [
            CGPoint(x: rect.minX + r, y: rect.minY + r),
            CGPoint(x: rect.maxX - r, y: rect.minY + r),
            CGPoint(x: rect.maxX - r, y: rect.maxY - r),
            CGPoint(x: rect.minX + r, y: rect.maxY - r),
        ]
        for index in 0...4 {
            let angle = Double(index) * 90 - 90
            path.addArc(center: centers[index % 4], radius: r,
                        startAngle: .degrees(angle - (index == 0 ? 45 : 90)),
                        endAngle: .degrees(angle - (index == 4 ? 45 : 0)), clockwise: false)
        }
        return path
    }

    func fraction(at point: CGPoint, side: CGFloat) -> CGFloat {
        let half = side / 2
        let x = point.x - half
        let y = point.y - half
        // Rotate the nearest edge onto the top edge before measuring arc length.
        let (edge, u, v): (CGFloat, CGFloat, CGFloat)
        if abs(y) >= abs(x) {
            (edge, u, v) = y < 0 ? (0, x, y) : (2, -x, -y)
        } else {
            (edge, u, v) = x > 0 ? (1, y, -x) : (3, -y, x)
        }
        let r = min(radius, half)
        let straight = half - r
        let length = 2 * straight + r * .pi / 2
        let arc = min(CGFloat.pi / 4, atan2(max(0, abs(u) - straight), max(0, -v - straight)))
        let distance = min(abs(u), straight) + r * arc
        return min(1, max(0, (edge + 0.5 + (u < 0 ? -distance : distance) / length) / 4))
    }
}

private struct CoverSeekBand: Shape {
    func path(in rect: CGRect) -> Path {
        CoverPerimeter().path(in: rect).strokedPath(StrokeStyle(lineWidth: 32, lineCap: .round))
    }
}

struct LandscapeCoverProgress: View {
    let side: CGFloat
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var clock = PlayerService.shared.clock
    @State private var preview: CGFloat?
    @State private var snappedChorusIndex: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var progress: CGFloat {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, CGFloat(clock.progress / player.duration)))
    }

    private struct NormalizedRingChorus: Identifiable {
        let id: Int
        let startFraction: CGFloat
        let endFraction: CGFloat
    }

    private var chorusEntries: [NormalizedRingChorus] {
        guard settings.chorusDisplayMode != .off, player.duration > 0 else { return [] }
        return player.chorusSegments.enumerated().compactMap { index, seg in
            let s = min(max(CGFloat(seg.startTime / player.duration), 0), 1)
            let e = min(max(CGFloat(seg.endTime / player.duration), 0), 1)
            guard e > s else { return nil }
            return NormalizedRingChorus(id: index, startFraction: s, endFraction: e)
        }
    }

    private func resolvedFraction(_ raw: CGFloat) -> (fraction: CGFloat, snappedIndex: Int?) {
        let clamped = min(1, max(0, raw))
        let entries = chorusEntries
        if !entries.isEmpty {
            let threshold: CGFloat = 0.022
            var best: (index: Int, fraction: CGFloat, dist: CGFloat)?
            for entry in entries {
                let dist = abs(clamped - entry.startFraction)
                if dist <= threshold && (best == nil || dist < best!.dist) {
                    best = (entry.id, entry.startFraction, dist)
                }
            }
            if let best {
                return (best.fraction, best.index)
            }
        }
        return (clamped, nil)
    }

    var body: some View {
        let border = CoverPerimeter()
        let fraction = preview ?? progress
        let mode = settings.chorusDisplayMode
        let entries = chorusEntries
        ZStack {
            border.stroke(.white.opacity(0.24), lineWidth: 2)
            if mode == .region {
                ForEach(entries) { entry in
                    border.trim(from: entry.startFraction, to: entry.endFraction)
                        .stroke(.white.opacity(0.55), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                }
            }
            border.trim(from: 0, to: fraction)
                .stroke(.white, style: StrokeStyle(lineWidth: preview == nil ? 3 : 5, lineCap: .round))
                .shadow(color: .white.opacity(0.55), radius: 4)
                .animation(reduceMotion || preview != nil ? nil : .linear(duration: 0.14), value: progress)
            if mode == .marker || mode == .region {
                ForEach(entries) { entry in
                    let isSnapped = preview != nil && snappedChorusIndex == entry.id
                    let dotWidth: CGFloat = isSnapped ? 8 : (mode == .marker ? 6.5 : 5.5)
                    border.trim(from: max(0, entry.startFraction - 0.001), to: max(0.001, entry.startFraction))
                        .stroke(.white.opacity(isSnapped ? 1 : 0.92), style: StrokeStyle(lineWidth: dotWidth, lineCap: .round))
                        .shadow(color: .black.opacity(0.45), radius: 2)
                }
            }
            border.trim(from: max(0, fraction - 0.001), to: fraction)
                .stroke(.white, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .shadow(color: .white, radius: 5)
                .animation(reduceMotion || preview != nil ? nil : .linear(duration: 0.14), value: progress)
            if let preview {
                Text(Formatters.duration(Double(preview) * player.duration))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.55), in: Capsule())
            }
        }
        .frame(width: side, height: side)
        .contentShape(CoverSeekBand())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard player.duration > 0 else { return }
                let raw = border.fraction(at: value.location, side: side)
                let hasDragged = hypot(value.translation.width, value.translation.height) > 6
                if hasDragged {
                    snappedChorusIndex = nil
                    preview = min(1, max(0, raw))
                } else {
                    let resolved = resolvedFraction(raw)
                    if let idx = resolved.snappedIndex, idx != snappedChorusIndex {
                        AppTouchFeedback.perform()
                    }
                    snappedChorusIndex = resolved.snappedIndex
                    preview = resolved.fraction
                }
            }
            .onEnded { value in
                let raw = border.fraction(at: value.location, side: side)
                let hasDragged = hypot(value.translation.width, value.translation.height) > 6
                let targetFraction = hasDragged ? min(1, max(0, raw)) : resolvedFraction(raw).fraction
                preview = nil
                snappedChorusIndex = nil
                seek(targetFraction)
            })
        .onChange(of: preview != nil) { dragging in
            player.isScrubbing = dragging
        }
        .onDisappear {
            if preview != nil {
                preview = nil
                snappedChorusIndex = nil
                player.isScrubbing = false
            }
        }
        .allowsHitTesting(player.duration > 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(Formatters.duration(clock.progress)) / \(Formatters.duration(player.duration))")
        .accessibilityAdjustableAction { direction in
            guard player.duration > 0 else { return }
            seek(progress + CGFloat((direction == .increment ? 10.0 : -10.0) / player.duration))
        }
    }

    private func seek(_ fraction: CGFloat) {
        guard player.duration > 0 else { return }
        AppTouchFeedback.perform()
        player.seek(to: Double(min(1, max(0, fraction))) * player.duration)
    }
}
#endif
