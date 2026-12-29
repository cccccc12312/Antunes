import SwiftUI
#if os(iOS)
import UIKit
import Combine

/// 使用原文的屏幕坐标。注音和翻译在原文两侧，整行中心不能作为开关前后的参照。
@MainActor
final class LyricOriginalAnchor {
    weak var marker: UIView?
    var lineID: Int?
    private var revision = 0
    private(set) var pinned = false

    func capture() {
        guard let marker, let window = marker.window, let lineID else { return }
        var ancestor = marker.superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scroll = ancestor as? UIScrollView, !scroll.isTracking, !scroll.isDecelerating else { return }
        let y = marker.convert(CGPoint.zero, to: window).y
        let width = scroll.bounds.width
        revision &+= 1
        let token = revision
        pinned = true
        // LazyVStack 首次重排后仍会修正估算高度。只在短暂的重排期内补偿，换行和触摸立即停止。
        for delay in [0.0, 0.016, 0.05, 0.12, 0.24] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak scroll, weak window] in
                guard let self, self.revision == token else { return }
                defer { if delay == 0.24 { self.pinned = false } }
                guard let scroll, let window, self.lineID == lineID, !scroll.isTracking,
                      !scroll.isDecelerating, scroll.bounds.width == width else {
                    self.revision &+= 1
                    self.pinned = false
                    return
                }
                scroll.layoutIfNeeded()
                guard let current = self.marker, current.window === window, current.isDescendant(of: scroll) else { return }
                let delta = current.convert(CGPoint.zero, to: window).y - y
                guard abs(delta) > 0.5 else { return }
                let lower = -scroll.adjustedContentInset.top
                let upper = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
                var point = scroll.contentOffset
                point.y = max(lower, min(upper, point.y + delta))
                UIView.performWithoutAnimation { scroll.setContentOffset(point, animated: false) }
            }
        }
    }
}

struct ActiveLyricPosition: View {
    let lineID: Int
    @State private var anchor = LyricOriginalAnchor()

    var body: some View {
        LyricOriginalMarker(anchor: anchor, lineID: lineID)
            .onReceive(SettingsManager.shared.$showLyricsTranslation.dropFirst()) { _ in anchor.capture() }
            .onReceive(SettingsManager.shared.$lyricsAnnotation.dropFirst()) { _ in anchor.capture() }
            .onReceive(PlayerService.shared.$lyrics.dropFirst()) { next in
                if next?.hasLocalReadings == true && SettingsManager.shared.lyricsAnnotation != .off { anchor.capture() }
            }
    }
}

struct LyricOriginalMarker: UIViewRepresentable {
    let anchor: LyricOriginalAnchor
    let lineID: Int
    func makeUIView(context: Context) -> UIView {
        let marker = UIView()
        marker.isUserInteractionEnabled = false
        return marker
    }
    func updateUIView(_ view: UIView, context: Context) {
        anchor.marker = view
        anchor.lineID = lineID
    }
}

#endif

struct AppleMusicLyricsInterface {
    let isVisible: Bool
    let onVisibilityChange: (Bool) -> Void
    let onInteraction: () -> Void
}

private struct AppleMusicLyricsInterfaceKey: EnvironmentKey {
    static let defaultValue: AppleMusicLyricsInterface? = nil
}

extension EnvironmentValues {
    var appleMusicLyricsInterface: AppleMusicLyricsInterface? {
        get { self[AppleMusicLyricsInterfaceKey.self] }
        set { self[AppleMusicLyricsInterfaceKey.self] = newValue }
    }
}

private struct AppleMusicLyricsScrollVisibilityTracker {
    private var downwardDistance: CGFloat = 0
    private var isInterfaceVisible = true

    mutating func begin(isInterfaceVisible: Bool) {
        downwardDistance = 0
        self.isInterfaceVisible = isInterfaceVisible
    }

    mutating func update(offsetDelta: CGFloat, hideThreshold: CGFloat) -> Bool? {
        guard offsetDelta.isFinite, hideThreshold.isFinite else { return nil }
        if offsetDelta < 0 {
            downwardDistance = 0
            guard !isInterfaceVisible else { return nil }
            isInterfaceVisible = true
            return true
        }
        guard offsetDelta > 0, isInterfaceVisible else { return nil }
        downwardDistance += offsetDelta
        guard downwardDistance >= max(hideThreshold, 1) else { return nil }
        downwardDistance = 0
        isInterfaceVisible = false
        return false
    }

    mutating func end() {
        downwardDistance = 0
    }
}

#if os(iOS)
private struct AppleMusicLyricsScrollObserver: UIViewRepresentable {
    let interface: AppleMusicLyricsInterface

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.interface = interface
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        if view.interface?.isVisible != interface.isVisible {
            view.tracker.begin(isInterfaceVisible: interface.isVisible)
        }
        view.interface = interface
        view.connect()
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.disconnect()
    }

    final class Probe: UIView {
        var interface: AppleMusicLyricsInterface?
        private var lastViewportSize = CGSize.zero
        var tracker = AppleMusicLyricsScrollVisibilityTracker()
        private weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?
        private var lastOffset: CGFloat = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { disconnect() } else { connect() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            connect()
        }

        func connect() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    guard scrollView !== scroll else { return }
                    disconnect()
                    scrollView = scroll
                    lastOffset = normalizedOffset(scroll)
                    lastViewportSize = scroll.bounds.size
                    scroll.panGestureRecognizer.addTarget(self, action: #selector(didPan(_:)))
                    observation = scroll.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                        self?.didScroll(scroll)
                    }
                    return
                }
                ancestor = view.superview
            }
        }

        func disconnect() {
            scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(didPan(_:)))
            observation = nil
            scrollView = nil
            tracker.end()
        }

        private func normalizedOffset(_ scroll: UIScrollView) -> CGFloat {
            let insets = scroll.adjustedContentInset
            let maximum = max(scroll.contentSize.height + insets.top + insets.bottom - scroll.bounds.height, 0)
            return min(max(scroll.contentOffset.y + insets.top, 0), maximum)
        }

        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began, let scrollView {
                lastOffset = normalizedOffset(scrollView)
                tracker.begin(isInterfaceVisible: interface?.isVisible ?? true)
            } else if gesture.state == .cancelled || gesture.state == .failed {
                tracker.end()
            }
        }

        private func didScroll(_ scroll: UIScrollView) {
            let offset = normalizedOffset(scroll)
            guard lastViewportSize == scroll.bounds.size else {
                lastViewportSize = scroll.bounds.size
                lastOffset = offset
                return
            }
            let delta = offset - lastOffset
            lastOffset = offset
            guard scroll.isDragging || scroll.isDecelerating else {
                tracker.end()
                return
            }
            if let visible = tracker.update(offsetDelta: delta, hideThreshold: 200) {
                interface?.onVisibilityChange(visible)
            }
        }
    }
}
#endif

/// 歌词列表的唯一实现：播放页与漫游横屏都挂这一份，后者只换容器与配色。
/// 当前行滚动后始终落在容器竖直中点（`scrollTo(anchor: .center)`）。
private struct PlayerLyricRowTopKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct PlayerLyricsList: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var lyricsCursor = PlayerService.shared.lyricsCursor

    var topInset: CGFloat = 120
    var bottomInset: CGFloat = 180
    var horizontalPadding: CGFloat = 32
    var primaryColor: Color = .white
    var secondaryColor: Color = .white
    var activeSize: CGFloat = 26
    var idleSize: CGFloat = 20
    var annotationSize: CGFloat = 15
    /// 擦亮（逐字跟随）那段文字的颜色；播放器白字，漫游浅底用黑字。
    var highlightColor: Color = .white
    /// 非当前行的字色透明度（播放页 0.45；漫游要和「当前行未擦亮那截」一致，传 0.28）。
    var inactiveOpacity: Double = 0.45
    /// 非当前行整行的额外淡出（播放页 0.72；漫游传 1，避免和 0.28 叠加后更淡）。
    var idleRowOpacity: Double = 0.72
    var isPlayerPage = false
    var activeAnchor: UnitPoint = .center
    var bottomMaskOverlayHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.playerBackdropInk) private var backdropInk
    @Environment(\.isLyricsTapSuppressed) private var isLyricsTapSuppressed
    @Environment(\.appleMusicLyricsInterface) private var appleMusicLyricsInterface
    private var annotationInk: Color {
        guard isPlayerPage, let backdropInk, !settings.playerFlowInk else { return secondaryColor }
        return whiteInk ? backdropInk : (settings.lyricInk ?? backdropInk)
    }
    private var whiteInk: Bool { isPlayerPage && settings.usesWhitePlayerLyrics }

    @State private var rowTops: [Int: CGFloat] = [:]
    @Namespace private var flowViewport
    @State private var viewportHeight: CGFloat = 0
    @State private var activeIndex: Int?
    @State private var isUserScrolling = false
    private static var lastScrollAt = Date.distantPast

    var body: some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 26) {
                        Color.clear.frame(height: topInset)
                        ForEach(lyrics.lines) { line in
                            lyricLine(line, isActive: line.id == activeIndex)
                                .id(line.id)
                                .background {
                                    if !whiteInk && settings.lyricsFlowEnabled {
                                        GeometryReader { geo in
                                            Color.clear.preference(
                                                key: PlayerLyricRowTopKey.self,
                                                value: [line.id: geo.frame(in: .named(flowViewport)).minY]
                                            )
                                        }
                                    }
                                }
                        }
                        Color.clear.frame(height: bottomInset)
                    }
                    .padding(.horizontal, horizontalPadding)
                    .background {
                        #if os(iOS)
                        if let interface = appleMusicLyricsInterface {
                            AppleMusicLyricsScrollObserver(interface: interface)
                        }
                        #endif
                    }
                }
                .background {
                    if let interface = appleMusicLyricsInterface {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !isLyricsTapSuppressed() else { return }
                                interface.onInteraction()
                            }
                    }
                }
                .coordinateSpace(name: flowViewport)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
                .onPreferenceChange(PlayerLyricRowTopKey.self) { rowTops = $0 }
                .lyricsScrollTracking(isUserScrolling: $isUserScrolling)
                .id(player.currentTrack?.id)
                .mask(lyricsViewportMask)
                .onChange(of: lyricsCursor.activeIndex) { index in
                    guard index != activeIndex else { return }
                    activeIndex = index
                    guard !isUserScrolling, let index else { return }
                    Self.lastScrollAt = Date()
                    withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.42)) {
                        proxy.scrollTo(index, anchor: activeAnchor)
                    }
                }
                .onAppear {
                    adoptCursor(proxy: proxy)
                }
                .onChange(of: player.currentTrack?.id) { _ in
                    activeIndex = nil
                    isUserScrolling = false
                }
                #if !os(iOS)
                .onChange(of: settings.showLyricsTranslation) { _ in
                    keepActiveLineAnchored(proxy: proxy)
                }
                .onChange(of: lyrics.hasLocalReadings) { ready in
                    guard ready, !isUserScrolling, SettingsManager.shared.lyricsAnnotation != .off else { return }
                    keepActiveLineAnchored(proxy: proxy)
                }
                .onChange(of: settings.lyricsAnnotation) { _ in
                    keepActiveLineAnchored(proxy: proxy)
                }
                #endif
            }
            .environment(\.dynamicTypeSize, .large)
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(primaryColor.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(primaryColor.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.isLoadingLyrics {
            ProgressView()
                .controlSize(.small)
                .tint(primaryColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text("暂无歌词")
                .font(.system(size: 15))
                .foregroundStyle(primaryColor.opacity(0.55))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var lyricsViewportMask: some View {
        let bottom = bottomMaskOverlayHeight > 0 && viewportHeight > 0
            ? min(1, max(0.12, (viewportHeight - bottomMaskOverlayHeight) / max(viewportHeight, 1)))
            : 1.0
        let stops: [Gradient.Stop] = bottomMaskOverlayHeight > 0
            ? [
                .init(color: .clear, location: 0),
                .init(color: .black, location: min(0.10, bottom * 0.2)),
                .init(color: .black, location: max(0.10, bottom - 0.10)),
                .init(color: .clear, location: bottom),
                .init(color: .clear, location: 1)
            ]
            : [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.12),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1)
            ]
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.34), value: bottom)
    }

    /// Jump straight to the line the song is on. Used when the view appears,
    /// where waiting for the next line change would leave the lyrics parked at
    /// the top. Scrolling is deferred a turn: the list has not laid out yet
    /// while `onAppear` runs, and `scrollTo` on an unlaid list does nothing.
    private func adoptCursor(proxy: ScrollViewProxy) {
        let index = lyricsCursor.activeIndex
        activeIndex = index
        guard let index else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(index, anchor: activeAnchor)
        }
    }

    /// 开关翻译或注音时以正在播放的这句为锚点立即无动画稳住位置，让上下歌词自然让位。
    private func keepActiveLineAnchored(proxy: ScrollViewProxy) {
        guard let index = activeIndex ?? lyricsCursor.activeIndex else { return }
        var noAnimation = Transaction(animation: nil)
        noAnimation.disablesAnimations = true
        withTransaction(noAnimation) {
            proxy.scrollTo(index, anchor: activeAnchor)
        }
        DispatchQueue.main.async {
            guard (activeIndex ?? lyricsCursor.activeIndex) == index else { return }
            withTransaction(noAnimation) {
                proxy.scrollTo(index, anchor: activeAnchor)
            }
        }
    }

    /// 颜色固定在视口上下两端，未测到位置时不按整首歌词的行号猜测。
    private func flowSlice(for id: Int) -> LyricFlowSlice? {
        guard let top = rowTops[id], viewportHeight > 0 else { return nil }
        let progress = Double(min(max(top / viewportHeight, 0), 1))
        return settings.flowRamp.slice(at: progress)
    }

    private func lyricLine(_ line: LyricLine, isActive: Bool) -> some View {
        let idleScale = min(0.98, idleSize / max(1, activeSize))
        return Button {
            guard !isLyricsTapSuppressed() else { return }
            AppTouchFeedback.perform()
            player.seek(to: line.time)
        } label: {
            VStack(alignment: settings.lyricsAlignment.frameAlignment.horizontal, spacing: 5) {
                if settings.lyricsAnnotation == .romaji, let romaji = line.romaji {
                    Text(romaji)
                        .font(.system(size: annotationSize, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.7 : 0.35))
                }
                // 与 AM 播放器一致：按当前行字号排版并保持字重不变，长句在列宽内自然折行；
                // 非当前行向下缩放（≤ 1），避免放大后超出容器右/两侧被裁切。
                LyricMainText(
                    line: line, isActive: isActive,
                    size: activeSize, weight: .bold,
                    verbatim: settings.verbatimLyrics,
                    inactiveOpacity: inactiveOpacity,
                    alignment: settings.lyricsAlignment.nsTextAlignment,
                    highlightColor: highlightColor,
                    flow: !whiteInk && settings.lyricsFlowEnabled ? flowSlice(for: line.id) : nil,
                    isPlayerPage: isPlayerPage
                )
                #if os(iOS)
                .background {
                    if isActive { ActiveLyricPosition(lineID: line.id) }
                }
                #endif
                if settings.showLyricsTranslation, let translation = line.translation {
                    Text(translation)
                        .font(.system(size: annotationSize + 1, weight: .medium))
                        .foregroundStyle(annotationInk.opacity(isActive ? 0.7 : 0.35))
                }
            }
            .multilineTextAlignment(settings.lyricsAlignment.textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: settings.lyricsAlignment.frameAlignment)
            .contentShape(Rectangle())
            .opacity(isPlayerPage && backdropInk != nil && !settings.playerFlowInk ? 1
                              : (isActive || isUserScrolling ? 1 : idleRowOpacity))
            .scaleEffect(isActive ? 1 : idleScale, anchor: settings.lyricsAlignment.scaleAnchor)
        }
        .buttonStyle(.plain)
        .animation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.36), value: isActive)
        .animation(.easeOut(duration: 0.25), value: isUserScrolling)
    }
}
