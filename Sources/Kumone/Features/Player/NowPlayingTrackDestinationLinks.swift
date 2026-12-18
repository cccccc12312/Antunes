import SwiftUI
#if os(iOS)
import UIKit
import CoreText
#endif

/// Links the current track metadata to its artist and album without requiring
/// the immersive presentation to own a second navigation stack.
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

    var body: some View {
        if scrolls {
            #if os(iOS)
            // Artist(s), the separator and album share one CATextLayer and one
            // scroll animation. Separate interactive views could be animated
            // independently by SwiftUI, making the two halves drift apart.
            InteractiveTrackTicker(
                track: track,
                font: platformFont ?? .preferredFont(forTextStyle: .body),
                color: color,
                showsAlbum: showsAlbum,
                centered: centerWhenFitting,
                onOpenDestination: onOpenDestination
            )
            #else
            MarqueeRow(centered: centerWhenFitting) { links }
            #endif
        } else {
            links
        }
    }

    private var links: some View {
        HStack(spacing: 0) {
            if artists.isEmpty {
                Text(track.artistNames)
            } else {
                ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                    if index > 0 {
                        Text(" / ")
                    }
                    Button {
                        onOpenDestination(track.artistDestination(artist))
                    } label: {
                        Text(artist.name)
                            .contentShape(Rectangle())
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开歌手：\(artist.name)")
                }
            }

            if showsAlbum, track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty {
                if !track.artistNames.isEmpty {
                    Text(" — ")
                }
                Button {
                    onOpenDestination(track.albumDestination)
                } label: {
                    Text(track.album.name)
                        .contentShape(Rectangle())
                        .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开专辑：\(track.album.name)")
            }
        }
        .font(font)
        .foregroundStyle(color)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
    }
}

#if os(iOS)
/// A single, continuously moving attributed string. Keeping the whole
/// "artist — album" line in one text layer makes it impossible for its parts
/// to receive different animations or overlap each other; taps are mapped back
/// to the artist/album runs through the presentation layer's current position.
private struct InteractiveTrackTicker: UIViewRepresentable {
    let track: Track
    let font: UIFont
    let color: Color
    let showsAlbum: Bool
    let centered: Bool
    let onOpenDestination: (Destination) -> Void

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
        view.onOpenDestination = onOpenDestination
        view.configure(track: track, font: font, color: UIColor(color),
                       showsAlbum: showsAlbum, centered: centered)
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
    private var attributed = NSAttributedString()
    private var links: [(range: NSRange, destination: Destination)] = []
    private struct LinkHitArea {
        let minX: CGFloat
        let maxX: CGFloat
        let destination: Destination
    }
    private var linkHitAreas: [LinkHitArea] = []
    private var font: UIFont = .preferredFont(forTextStyle: .body)
    private var textColor: UIColor = .white
    private var showsAlbum = true
    private var centered = false
    var onOpenDestination: ((Destination) -> Void)?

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
        isAccessibilityElement = true
        accessibilityTraits = .button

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

    func configure(track: Track, font: UIFont, color: UIColor, showsAlbum: Bool, centered: Bool) {
        let rebuilt = self.font != font || self.showsAlbum != showsAlbum || textColor != color
        self.font = font
        self.textColor = color
        self.showsAlbum = showsAlbum
        self.centered = centered

        var runs: [(text: String, destination: Destination?)] = []
        let artists = track.artists.filter { ($0.id > 0 || $0.qqMid?.isEmpty == false) && !$0.name.isEmpty }
        if artists.isEmpty {
            runs.append((track.artistNames, nil))
        } else {
            for (index, artist) in artists.enumerated() {
                if index > 0 { runs.append((" / ", nil)) }
                runs.append((artist.name, track.artistDestination(artist)))
            }
        }
        if showsAlbum, track.album.id > 0 || track.qqAlbumMID != nil, !track.album.name.isEmpty {
            if !track.artistNames.isEmpty { runs.append((" — ", nil)) }
            runs.append((track.album.name, track.albumDestination))
        }

        let composed = NSMutableAttributedString()
        var newLinks: [(range: NSRange, destination: Destination)] = []
        for run in runs {
            let start = composed.length
            composed.append(NSAttributedString(string: run.text))
            if let destination = run.destination {
                newLinks.append((NSRange(location: start, length: (run.text as NSString).length), destination))
            }
        }
        let newText = composed.string
        let changed = rebuilt || newText != text || laidOutFor == .zero
        text = newText
        links = newLinks
        accessibilityLabel = newText
        guard changed else { return }

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        attributed = NSAttributedString(string: newText, attributes: attributes)
        // CATextLayer draws through CoreText. Measure the tappable runs on the
        // same typeset line so point coordinates map to glyph positions rather
        // than being treated as UTF-16 character indices.
        let line = CTLineCreateWithAttributedString(attributed)
        linkHitAreas = links.map { link in
            let start = CTLineGetOffsetForStringIndex(line, link.range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(link.range), nil)
            return LinkHitArea(minX: min(start, end), maxX: max(start, end), destination: link.destination)
        }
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

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, needsMarquee || !text.isEmpty else { return }
        let location = touch.location(in: self)
        let distance = textWidth + Self.gap
        // Follow the render server's current position, not the model layer.
        let originX = scroller.presentation()?.position.x ?? scroller.position.x
        let rawX = location.x - originX
        let contentX: CGFloat
        if needsMarquee {
            // Both copies show the same line. Wrap any touch during the loop
            // back into the first copy so artist and album stay tappable while
            // the text is moving.
            var wrapped = rawX.truncatingRemainder(dividingBy: distance)
            if wrapped < 0 { wrapped += distance }
            guard wrapped <= textWidth else { return }
            contentX = wrapped
        } else {
            contentX = rawX
        }
        let slop: CGFloat = 2
        if let link = linkHitAreas.first(where: { contentX >= $0.minX - slop && contentX <= $0.maxX + slop }) {
            onOpenDestination?(link.destination)
        }
    }
}
#endif
