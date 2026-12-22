import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Presents the current track's artist(s) and album as one unified control
/// that opens a menu listing "前往歌手" in order followed by "前往专辑".
struct NowPlayingTrackDestinationLinks: View {
    let track: Track
    let font: Font
    let color: Color
    var showsAlbum: Bool = true
    var scrolls: Bool = false
    var centerWhenFitting: Bool = false
    /// Native ticker metrics. The SwiftUI `font` cannot be queried for glyph
    /// widths, and the artist/album row must be laid out as one string.
    var platformFont: PlatformFont? = nil
    let onOpenDestination: (Destination) -> Void

    private var artists: [ArtistRef] {
        track.artists.filter { ($0.id > 0 || $0.qqMid?.isEmpty == false) && !$0.name.isEmpty }
    }

    private var hasAlbum: Bool {
        (track.album.id > 0 || track.qqAlbumMID?.isEmpty == false) && !track.album.name.isEmpty
    }

    private var displayText: String {
        let artistText = artists.isEmpty
            ? track.artistNames
            : artists.map(\.name).joined(separator: " / ")
        if showsAlbum, !track.album.name.isEmpty {
            return artistText.isEmpty ? track.album.name : "\(artistText) — \(track.album.name)"
        }
        return artistText
    }

    var body: some View {
        if !artists.isEmpty || hasAlbum {
            Menu {
                if !artists.isEmpty {
                    Section("前往歌手") {
                        ForEach(Array(artists.enumerated()), id: \.offset) { _, artist in
                            Button {
                                #if os(iOS)
                                AppTouchFeedback.perform()
                                #endif
                                onOpenDestination(track.artistDestination(artist))
                            } label: {
                                Label(artist.name, systemImage: "person")
                            }
                        }
                    }
                }
                if hasAlbum {
                    Section("前往专辑") {
                        Button {
                            #if os(iOS)
                            AppTouchFeedback.perform()
                            #endif
                            onOpenDestination(track.albumDestination)
                        } label: {
                            Label(track.album.name, systemImage: "opticaldisc")
                        }
                    }
                }
            } label: {
                subtitleSurface
                    .frame(maxWidth: .infinity, alignment: centerWhenFitting ? .center : .leading)
                    .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .buttonStyle(.plain)
            .accessibilityLabel(displayText)
            .accessibilityHint("打开歌手与专辑菜单")
        } else {
            subtitleSurface
        }
    }

    @ViewBuilder
    private var subtitleSurface: some View {
        if scrolls {
            #if os(iOS)
            InteractiveTrackTicker(
                text: displayText,
                font: platformFont ?? .preferredFont(forTextStyle: .body),
                color: color,
                centered: centerWhenFitting
            )
            .allowsHitTesting(false)
            #else
            MarqueeRow(centered: centerWhenFitting) { staticText }
            #endif
        } else {
            staticText
        }
    }

    private var staticText: some View {
        Text(displayText)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.vertical, 3)
    }
}

#if os(iOS)
/// A single, continuously moving text layer for the unified artist/album line.
/// Touch and accessibility handling are owned by the enclosing SwiftUI `Menu`.
private struct InteractiveTrackTicker: UIViewRepresentable {
    let text: String
    let font: UIFont
    let color: Color
    let centered: Bool

    func makeUIView(context: Context) -> InteractiveTrackTickerView {
        let view = InteractiveTrackTickerView()
        configure(view)
        return view
    }

    func updateUIView(_ view: InteractiveTrackTickerView, context: Context) {
        configure(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: InteractiveTrackTickerView, context: Context) -> CGSize? {
        let height = uiView.preferredHeight
        let width = proposal.width ?? uiView.preferredWidth
        return CGSize(width: width.isFinite ? width : uiView.preferredWidth, height: height)
    }

    private func configure(_ view: InteractiveTrackTickerView) {
        view.configure(text: text, font: font, color: UIColor(color), centered: centered)
    }
}

private final class InteractiveTrackTickerView: UIView {
    private static let gap: CGFloat = 32
    private static let speed: CGFloat = 24
    private static let leadIn: CFTimeInterval = 1.6
    private static let fadeFraction: CGFloat = 0.06

    private let scroller = CALayer()
    private let first = CATextLayer()
    private let second = CATextLayer()
    private let fade = CAGradientLayer()

    private var text = ""
    private var attributed = NSAttributedString(string: "")
    private var font: UIFont = .preferredFont(forTextStyle: .body)
    private var textColor: UIColor = .white
    private var centered = false

    private var textWidth: CGFloat = 0
    private var lineHeight: CGFloat = 0
    private var laidOutFor: CGSize = .zero
    private var needsMarquee: Bool { textWidth > bounds.width + 1 }

    var preferredWidth: CGFloat { max(1, textWidth) }
    var preferredHeight: CGFloat { max(1, lineHeight + 6) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false

        layer.addSublayer(scroller)
        scroller.addSublayer(first)
        scroller.addSublayer(second)
        layer.mask = fade
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        for textLayer in [first, second] {
            textLayer.truncationMode = .none
            textLayer.isWrapped = false
            textLayer.alignmentMode = .left
            textLayer.contentsScale = UIScreen.main.scale
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been used") }

    func configure(text newText: String, font: UIFont, color: UIColor, centered: Bool) {
        let rebuilt = self.font != font || textColor != color || self.centered != centered
        self.font = font
        self.textColor = color
        self.centered = centered

        let changed = rebuilt || newText != text || laidOutFor == .zero
        text = newText
        guard changed else { return }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        attributed = NSAttributedString(string: newText, attributes: attributes)
        for textLayer in [first, second] {
            textLayer.string = attributed
        }
        lineHeight = ceil(font.ascender - font.descender)
        textWidth = ceil(attributed.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        ).width)
        relayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutFor else { return }
        relayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let scale = window?.screen.scale ?? UIScreen.main.scale
        first.contentsScale = scale
        second.contentsScale = scale
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        first.string = attributed
        second.string = attributed
    }

    private func relayout() {
        guard bounds.width > 0, bounds.height > 0, textWidth > 0 else { return }
        laidOutFor = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let y = ((bounds.height - lineHeight) / 2).rounded()
        first.frame = CGRect(x: 0, y: y, width: textWidth, height: lineHeight)
        second.frame = CGRect(x: textWidth + Self.gap, y: y, width: textWidth, height: lineHeight)
        second.isHidden = !needsMarquee
        scroller.anchorPoint = .zero
        scroller.bounds = CGRect(x: 0, y: 0,
                                 width: needsMarquee ? textWidth * 2 + Self.gap : textWidth,
                                 height: bounds.height)
        let restX: CGFloat = needsMarquee ? 0 : (centered ? ((bounds.width - textWidth) / 2).rounded() : 0)
        scroller.position = CGPoint(x: restX, y: 0)
        fade.frame = bounds
        fade.colors = fadeColors()
        fade.locations = fadeLocations()

        CATransaction.commit()
        restartAnimation(restX: restX)
    }

    private func fadeColors() -> [CGColor] {
        let opaque = UIColor.black.cgColor
        let clear = UIColor.black.withAlphaComponent(0).cgColor
        guard needsMarquee else { return [opaque, opaque, opaque, opaque] }
        return [clear, opaque, opaque, clear]
    }

    private func fadeLocations() -> [NSNumber] {
        guard needsMarquee else { return [0, 0, 1, 1] }
        return [0, NSNumber(value: Self.fadeFraction),
                NSNumber(value: 1 - Self.fadeFraction), 1]
    }

    private func restartAnimation(restX: CGFloat) {
        scroller.removeAnimation(forKey: "artistAlbumMarquee")
        guard needsMarquee, !Platform.isReduceMotionEnabled else { return }

        let distance = textWidth + Self.gap
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = restX
        animation.toValue = restX - distance
        animation.duration = CFTimeInterval(distance / Self.speed)
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.beginTime = CACurrentMediaTime() + Self.leadIn
        scroller.add(animation, forKey: "artistAlbumMarquee")
    }
}
#endif
