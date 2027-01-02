import SwiftUI

// MARK: - Skeletons

struct SkeletonView: View {
    var cornerRadius: CGFloat = Theme.Radius.standard

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.5) / 1.5
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.quaternary.opacity(0.5))
                .overlay(
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [.clear, .primary.opacity(0.08), .clear],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: (geo.size.width * 1.6) * phase - geo.size.width * 0.6)
                    }
                )
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

struct SkeletonCardView: View {
    var size: CGFloat = Theme.Layout.cardSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SkeletonView().frame(width: size, height: size)
            SkeletonView(cornerRadius: 4).frame(width: size * 0.8, height: 12)
            SkeletonView(cornerRadius: 4).frame(width: size * 0.5, height: 10)
        }
    }
}

struct SkeletonShelf: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Layout.sectionHeaderSpacing) {
            SkeletonView(cornerRadius: 4).frame(width: 120, height: 20)
            GeometryReader { geometry in
                let cardSize = Theme.Layout.fittedShelfCardSize(availableWidth: geometry.size.width, leadingInset: 0)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(0..<6, id: \.self) { _ in
                            SkeletonCardView(size: cardSize)
                        }
                    }
                }
            }
            .frame(height: Theme.Layout.coverShelfHeight)
        }
    }
}

// MARK: - Staggered entrance

private enum AnimationCache {
    nonisolated(unsafe) static var animated = Set<String>()

    static func hasAnimated(_ key: String) -> Bool { animated.contains(key) }

    static func markAnimated(_ key: String) {
        if animated.count > 600 { animated.removeAll() }
        animated.insert(key)
    }
}

struct StaggeredAppearanceModifier: ViewModifier {
    let index: Int
    var itemID: String

    @State private var isVisible = false

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .offset(y: isVisible ? 0 : 16)
            .onAppear {
                if Platform.isReduceMotionEnabled
                    || AnimationCache.hasAnimated(itemID) {
                    isVisible = true
                    return
                }
                withAnimation(AppAnimation.snappy.delay(AppAnimation.stagger(for: index))) {
                    isVisible = true
                }
                AnimationCache.markAnimated(itemID)
            }
    }
}

extension View {
    func staggeredAppearance(index: Int, id: String) -> some View {
        modifier(StaggeredAppearanceModifier(index: index, itemID: id))
    }
}

// MARK: - Section header

struct SectionHeader: View {
    let title: LocalizedStringKey
    var subtitle: String?
    var action: (() -> Void)?
    /// 平台板块标题比常规区块标题略大一号。
    var titleFont: Font = .title2.weight(.semibold)

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(titleFont)
                            .foregroundStyle(.primary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    withAnimation(AppAnimation.quick) { isHovering = hovering }
                }
            } else {
                Text(title)
                    .font(titleFont)
            }
            if let subtitle {
                Text(L(subtitle))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: - Badges

struct PlayCountBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
            Text(Formatters.playCount(count))
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(.black.opacity(0.35), in: Capsule())
        .appMaterial(.ultraThinMaterial.opacity(0.6), in: Capsule())
    }
}

/// 全局不显示 VIP 标识；保留类型以便各处的调用点不用改。
struct VIPBadge: View {
    var body: some View { EmptyView() }
}

struct QualityTag: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .stroke(Theme.accent.opacity(0.7), lineWidth: 1)
            )
    }
}

// MARK: - Hover play overlay

struct PlayOverlayButton: View {
    var visible: Bool
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        #if os(macOS)
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(Theme.onAccent)
                .frame(width: size, height: size)
                .background(Theme.accent.opacity(0.92), in: Circle())
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        #else
        EmptyView()
        #endif
    }
}

// MARK: - Marquee

/// Scrolls text horizontally when it overflows, with faded edges.
///
/// Driven by Core Animation rather than SwiftUI. This view sits permanently in
/// the player bar, and a `repeatForever` SwiftUI animation keeps the entire view
/// graph re-rendering for as long as it runs — measured at ~15% of a core, for
/// as long as the current title happened to be long enough to scroll. A
/// `CABasicAnimation` is handed to the render server once and then costs this
/// process nothing.
struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 13
    var fontWeight: PlatformFont.Weight = .medium
    /// Optional explicit color for light text on dark player art. When nil,
    /// the view keeps the system label color and follows appearance changes.
    var tint: PlatformColor? = nil
    /// Takes only the width the text needs, up to what it is offered, so a
    /// view placed after it follows the text instead of the far edge.
    var hugsText = false

    var body: some View {
        MarqueeTextView.Representable(
            text: text, fontSize: fontSize, weight: fontWeight,
            hugsText: hugsText, tint: tint
        )
    }
}

final class MarqueeTextView: PlatformView {
    /// Gap between the two copies of the text.
    private static let gap: CGFloat = 32
    /// Points per second.
    private static let speed: CGFloat = 24
    /// Pause before a new title starts travelling, so it can be read first.
    private static let leadIn: CFTimeInterval = 1.6
    private static let fadeFraction = 0.06

    private let scroller = CALayer()
    private let first = CATextLayer()
    private let second = CATextLayer()
    private let fade = CAGradientLayer()

    private var text: String
    private var fontSize: CGFloat
    private var weight: PlatformFont.Weight
    private var tint: PlatformColor?
    private var textWidth: CGFloat = 0
    /// Guards against re-running layout on every display cycle: the host view
    /// calls layout() each frame while an animation is in flight, and tearing
    /// the animation down and rebuilding it there costs more than the SwiftUI
    /// version ever did.
    private var laidOutFor: CGSize = .zero
    private var needsMarquee: Bool { textWidth > bounds.width + 1 }

    /// `NSView.layer` is optional (needs `wantsLayer`); `UIView.layer` is not.
    /// A single optional accessor lets the shared setup code work on both.
    private var hostLayer: CALayer? { layer }

    init(text: String, fontSize: CGFloat, weight: PlatformFont.Weight, tint: PlatformColor? = nil) {
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        self.tint = tint
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        #endif
        hostLayer?.addSublayer(scroller)
        scroller.addSublayer(first)
        scroller.addSublayer(second)
        hostLayer?.mask = fade
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        for textLayer in [first, second] {
            textLayer.contentsScale = 2
            textLayer.truncationMode = .none
            textLayer.isWrapped = false
        }
        applyText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(text: String, fontSize: CGFloat, weight: PlatformFont.Weight, tint: PlatformColor? = nil) {
        guard text != self.text || fontSize != self.fontSize || weight != self.weight
                || tint != self.tint else { return }
        self.text = text
        self.fontSize = fontSize
        self.weight = weight
        self.tint = tint
        applyText()
        relayout()
    }

    private var font: PlatformFont { .systemFont(ofSize: fontSize, weight: weight) }

    private var labelColor: CGColor {
        if let tint { return tint.cgColor }
        #if os(macOS)
        return NSColor.labelColor.cgColor
        #else
        return UIColor.label.cgColor
        #endif
    }

    static func textWidth(_ text: String, fontSize: CGFloat, weight: PlatformFont.Weight) -> CGFloat {
        let font = PlatformFont.systemFont(ofSize: fontSize, weight: weight)
        return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    private func applyText() {
        let font = self.font
        textWidth = Self.textWidth(text, fontSize: fontSize, weight: weight)
        for textLayer in [first, second] {
            textLayer.string = text
            textLayer.font = font
            textLayer.fontSize = fontSize
            textLayer.foregroundColor = labelColor
        }
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // A CGColor is a snapshot; unlike a dynamic NSColor it won't follow the
        // appearance on its own.
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        first.foregroundColor = labelColor
        second.foregroundColor = labelColor
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let scale = window?.screen.scale ?? 2
        first.contentsScale = scale
        second.contentsScale = scale
        relayout()
    }
    #endif

    private func relayout() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        laidOutFor = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let lineHeight = ceil(font.ascender - font.descender)
        let y = ((bounds.height - lineHeight) / 2).rounded()
        first.frame = CGRect(x: 0, y: y, width: textWidth, height: lineHeight)
        second.frame = CGRect(x: textWidth + Self.gap, y: y, width: textWidth, height: lineHeight)
        second.isHidden = !needsMarquee
        scroller.anchorPoint = .zero
        scroller.bounds = CGRect(x: 0, y: 0,
                                 width: textWidth * 2 + Self.gap, height: bounds.height)
        scroller.position = .zero
        fade.frame = bounds
        fade.colors = fadeColors()
        fade.locations = fadeLocations()

        CATransaction.commit()
        restartAnimation()
    }

    private func fadeColors() -> [CGColor] {
        let opaque = PlatformColor.black.cgColor
        let clear = PlatformColor.black.withAlphaComponent(0).cgColor
        guard needsMarquee else { return [opaque, opaque, opaque, opaque] }
        return [clear, opaque, opaque, clear]
    }

    private func fadeLocations() -> [NSNumber] {
        guard needsMarquee else { return [0, 0, 1, 1] }
        return [0, NSNumber(value: Self.fadeFraction),
                NSNumber(value: 1 - Self.fadeFraction), 1]
    }

    private func restartAnimation() {
        scroller.removeAnimation(forKey: "marquee")
        guard needsMarquee, !Platform.isReduceMotionEnabled else { return }

        let distance = textWidth + Self.gap
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.byValue = -distance
        animation.duration = CFTimeInterval(distance / Self.speed)
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.beginTime = CACurrentMediaTime() + Self.leadIn
        scroller.add(animation, forKey: "marquee")
    }

    // MARK: Bridge

    struct Representable: PlatformViewRepresentable {
        let text: String
        let fontSize: CGFloat
        let weight: PlatformFont.Weight
        let hugsText: Bool
        let tint: PlatformColor?

        #if os(macOS)
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarqueeTextView, context: Context) -> CGSize? {
            hugging(proposal)
        }
        #else
        func sizeThatFits(_ proposal: ProposedViewSize, uiView: MarqueeTextView, context: Context) -> CGSize? {
            hugging(proposal)
        }
        #endif

        private func hugging(_ proposal: ProposedViewSize) -> CGSize? {
            guard hugsText else { return nil }
            let needed = MarqueeTextView.textWidth(text, fontSize: fontSize, weight: weight)
            let width = proposal.width.map { min($0, needed) } ?? needed
            return CGSize(width: width, height: proposal.height ?? fontSize * 1.3)
        }

        #if os(macOS)
        func makeNSView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight, tint: tint)
        }
        func updateNSView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight, tint: tint)
        }
        #else
        func makeUIView(context: Context) -> MarqueeTextView {
            MarqueeTextView(text: text, fontSize: fontSize, weight: weight, tint: tint)
        }
        func updateUIView(_ view: MarqueeTextView, context: Context) {
            view.update(text: text, fontSize: fontSize, weight: weight, tint: tint)
        }
        #endif
    }
}

// MARK: - Marquee row

private struct MarqueeRowContentSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        value = CGSize(
            width: max(value.width, next.width),
            height: max(value.height, next.height)
        )
    }
}

private struct MarqueeRowContainerWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Wraps arbitrary single-line content (for example linked artist and album
/// buttons) and loops it horizontally when it is wider than the available
/// space. Short content keeps the original layout, optionally centered.
struct MarqueeRow<Content: View>: View {
    var centered: Bool
    var gap: CGFloat
    var speed: CGFloat
    var delay: Double
    let content: () -> Content

    @State private var contentWidth: CGFloat = 0
    @State private var contentHeight: CGFloat = 20
    @State private var containerWidth: CGFloat = 0
    @State private var animate = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        centered: Bool = false,
        gap: CGFloat = 32,
        speed: CGFloat = 24,
        delay: Double = 1.6,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.centered = centered
        self.gap = gap
        self.speed = speed
        self.delay = delay
        self.content = content
    }

    private var overflows: Bool {
        containerWidth > 0 && contentWidth > containerWidth + 1
    }

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: contentHeight)
            .overlay(alignment: .leading) {
                HStack(spacing: gap) {
                    content()
                        .fixedSize(horizontal: true, vertical: true)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: MarqueeRowContentSizeKey.self,
                                    value: proxy.size
                                )
                            }
                        )
                    if overflows {
                        content()
                            .fixedSize(horizontal: true, vertical: true)
                            .accessibilityHidden(true)
                    }
                }
                .fixedSize(horizontal: true, vertical: true)
                .offset(x: overflows && animate ? -(contentWidth + gap) : 0)
                .frame(
                    width: max(containerWidth, 1),
                    alignment: overflows ? .leading : (centered ? .center : .leading)
                )
                .clipped()
                .mask(
                    LinearGradient(
                        stops: overflows
                            ? [.init(color: .clear, location: 0),
                               .init(color: .black, location: 0.06),
                               .init(color: .black, location: 0.94),
                               .init(color: .clear, location: 1)]
                            : [.init(color: .black, location: 0),
                               .init(color: .black, location: 1)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
            }
            .clipped()
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: MarqueeRowContainerWidthKey.self,
                        value: proxy.size.width
                    )
                }
            )
            .onPreferenceChange(MarqueeRowContentSizeKey.self) { size in
                guard abs(size.width - contentWidth) > 0.5
                        || abs(size.height - contentHeight) > 0.5 else { return }
                contentWidth = size.width
                contentHeight = max(size.height, 1)
                restart()
            }
            .onPreferenceChange(MarqueeRowContainerWidthKey.self) { width in
                guard abs(width - containerWidth) > 0.5 else { return }
                containerWidth = width
                restart()
            }
            .onChange(of: overflows) { _ in restart() }
            .onAppear { restart() }
    }

    private func restart() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { animate = false }
        guard overflows, !reduceMotion, speed > 0 else { return }
        let distance = contentWidth + gap
        let duration = Double(distance / speed)
        DispatchQueue.main.async {
            withAnimation(
                .linear(duration: duration)
                    .delay(delay)
                    .repeatForever(autoreverses: false)
            ) {
                animate = true
            }
        }
    }
}

// MARK: - Locate glyph

/// 定位当前歌曲：实心圆点 + 四段断环，缺口落在四个斜角上。
/// iOS 与 Android（`icons.locate`）共用同一条几何，避免两端图标不一致。
struct LocateGlyph: View {
    var size: CGFloat = 20
    var color: Color = .primary

    /// 参考图按 48×48 画：环半径 15、描边 3.2、圆点半径 6.2。
    private var scale: CGFloat { size / 48 }

    var body: some View {
        ZStack {
            ForEach(Array(stride(from: 58.0, to: 360.0, by: 90.0)), id: \.self) { start in
                Path { path in
                    path.addArc(center: CGPoint(x: size / 2, y: size / 2),
                                radius: 15 * scale,
                                startAngle: .degrees(start),
                                endAngle: .degrees(start + 64),
                                clockwise: false)
                }
                .stroke(color, style: StrokeStyle(lineWidth: 3.2 * scale, lineCap: .round))
            }
            Circle()
                .fill(color)
                .frame(width: 12.4 * scale, height: 12.4 * scale)
        }
        .frame(width: size, height: size)
    }
}
