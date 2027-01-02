// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Coda KaraokeGlyphRenderer / KaraokeLyricLine / LyricHighlightRevealProgress / LyricLongToneEmphasis.
// Scoped exclusively to Apple Music style lyrics visual appearance & wipe animation.
#if os(iOS)
import CoreGraphics
import CoreText
import Foundation
import NaturalLanguage
import QuartzCore
import SwiftUI
import UIKit

/// Apple Music 风格专用逐字擦亮视图（移植自 Coda 的 KaraokeLyricLine + KaraokeGlyphRenderer）：
/// 仅改变逐字擦亮的外观与动效（柔边渐变擦亮、微上浮、长音膨胀强调、预缓存辉光），
/// 不改变行高几何、歌词解析或滚动跟随逻辑。
struct AMKaraokeLyricLine: UIViewRepresentable {
    @Environment(\.applePlayerSystemFont) private var systemOnly
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    var color: Color = .white
    var alignment: NSTextAlignment = .left
    var rounded: Bool = false
    var revision: UInt = 0
    let playing: Bool

    func makeUIView(context: Context) -> AMKaraokeLineView {
        let view = AMKaraokeLineView()
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    systemOnly: systemOnly, revision: revision, playing: playing)
        return view
    }

    func updateUIView(_ view: AMKaraokeLineView, context: Context) {
        view.update(line: line, words: words, size: size, weight: weight,
                    color: color, alignment: alignment, rounded: rounded,
                    systemOnly: systemOnly, revision: revision, playing: playing)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AMKaraokeLineView, context: Context) -> CGSize? {
        AMKaraokeLineContent.fittedSize(line: line, size: size, weight: weight,
                                        alignment: alignment, rounded: rounded,
                                        systemOnly: systemOnly, width: proposal.width)
    }
}

final class AMKaraokeLineView: UIView {
    private var content = AMKaraokeLineContent()
    private var playing = false
    private var revision: UInt = 0
    private var displayLink: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                weight: Font.Weight, color: Color, alignment: NSTextAlignment,
                rounded: Bool, systemOnly: Bool, revision: UInt, playing: Bool) {
        let changed = content.update(line: line, words: words, size: size, weight: weight,
                                     color: UIColor(color), alignment: alignment, rounded: rounded,
                                     systemOnly: systemOnly)
        let resynced = revision != self.revision
        self.revision = revision
        if playing != self.playing {
            self.playing = playing
            if playing && window != nil {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        if changed || resynced {
            setNeedsDisplay()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopDisplayLink()
        } else if playing {
            startDisplayLink()
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.textMatrix = .identity
        // Core Text 坐标系原点在左下，UIKit 坐标系原点在左上，翻转后再绘制。
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        let scale = window?.screen.scale ?? UIScreen.main.scale
        content.draw(in: bounds, context: context, at: PlayerService.shared.livePlaybackTime, scale: scale)
        context.restoreGState()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let dirty = content.invalidatedRect(at: PlayerService.shared.livePlaybackTime) else { return }
        // 把 Core Text 坐标系里的脏区翻回 UIKit 坐标系。
        let flipped = CGRect(x: dirty.minX, y: bounds.height - dirty.maxY, width: dirty.width, height: dirty.height)
        setNeedsDisplay(flipped.intersection(bounds.insetBy(dx: -64, dy: -64)))
    }
}

@MainActor
private struct AMKaraokeLineContent {
    private var renderer = AMKaraokeGlyphRenderer()
    private var inputs: Inputs?

    private struct Inputs: Equatable {
        let line: LyricLine
        let words: [LyricWord]
        let size: CGFloat
        let weight: Font.Weight
        let color: UIColor
        let alignment: NSTextAlignment
        let rounded: Bool
        let systemOnly: Bool
        let fontName: String
        let furigana: Bool
    }

    private static func activeFontName(systemOnly: Bool) -> String {
        systemOnly
            ? (UserDefaults.standard.string(forKey: "appleMusic.lyricsFontName") ?? "")
            : LyricFont.selectedName
    }

    @discardableResult
    mutating func update(line: LyricLine, words: [LyricWord], size: CGFloat,
                         weight: Font.Weight, color: UIColor,
                         alignment: NSTextAlignment, rounded: Bool,
                         systemOnly: Bool) -> Bool {
        let next = Inputs(line: line, words: words, size: size, weight: weight, color: color,
                          alignment: alignment, rounded: rounded, systemOnly: systemOnly,
                          fontName: Self.activeFontName(systemOnly: systemOnly),
                          furigana: SettingsManager.shared.lyricsAnnotation == .furigana)
        guard next != inputs else { return false }
        inputs = next
        let style = RubyAttributedString.Style(
            size: size,
            weight: weight.platform,
            color: color,
            rubyColor: color.withAlphaComponent(color.cgColor.alpha * 0.72),
            rubyScale: 0.5,
            alignment: alignment,
            rounded: rounded,
            systemOnly: systemOnly
        )
        renderer.update(line: line, words: words, segments: Self.segments(for: line), style: style, glowColor: color.cgColor)
        return true
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval, scale: CGFloat) {
        renderer.draw(in: bounds, context: context, at: time, scale: scale)
    }

    mutating func invalidatedRect(at time: TimeInterval) -> CGRect? {
        renderer.invalidatedRect(at: time)
    }

    static func fittedSize(line: LyricLine, size: CGFloat, weight: Font.Weight,
                           alignment: NSTextAlignment, rounded: Bool,
                           systemOnly: Bool, width: CGFloat?) -> CGSize {
        let proposed = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let segments = segments(for: line)
        let key = SizeKey(segments: segments, size: size, weight: weight, alignment: alignment,
                          rounded: rounded, systemOnly: systemOnly,
                          fontName: activeFontName(systemOnly: systemOnly), width: proposed)
        if let cached = sizeCache[key] { return cached }
        let style = RubyAttributedString.Style(
            size: size, weight: weight.platform, color: .white, rubyColor: .white,
            rubyScale: 0.5, alignment: alignment, rounded: rounded, systemOnly: systemOnly
        )
        let attributed = RubyAttributedString.make(segments, style: style)
        let result: CGSize
        if let proposed {
            let fitted = RubyAttributedString.fittedSize(attributed, width: proposed)
            result = CGSize(width: proposed, height: ceil(fitted.height))
        } else {
            let fitted = RubyAttributedString.fittedSize(attributed, width: .greatestFiniteMagnitude)
            result = CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        }
        if sizeCache.count >= 256 { sizeCache.removeAll(keepingCapacity: true) }
        sizeCache[key] = result
        return result
    }

    private struct SizeKey: Hashable {
        let segments: [RubySegment]
        let size: CGFloat
        let weight: Font.Weight
        let alignment: NSTextAlignment
        let rounded: Bool
        let systemOnly: Bool
        let fontName: String
        let width: CGFloat?
    }

    private static var sizeCache: [SizeKey: CGSize] = [:]

    private static func segments(for line: LyricLine) -> [RubySegment] {
        if SettingsManager.shared.lyricsAnnotation == .furigana, let furigana = line.furigana {
            return furigana
        }
        return [RubySegment(line.text)]
    }
}

// MARK: - Core Text Glyph Tile Renderer (Coda)

@MainActor
private struct AMKaraokeGlyphRenderer {
    struct Tile {
        let image: CGImage
        let rect: CGRect
        let timings: [AMLyricTimingAttribute]
        let begin: TimeInterval
        let finish: TimeInterval
        let glow = GlowCache()

        init(image: CGImage, rect: CGRect, timings: [AMLyricTimingAttribute]) {
            self.image = image
            self.rect = rect
            self.timings = timings
            begin = timings.map { min($0.startTime, $0.syllableStartTime, $0.wordStartTime) }.min() ?? 0
            finish = timings.map { timing in
                let span = max(timing.wordEndTime - timing.wordStartTime,
                               timing.syllableEndTime - timing.syllableStartTime, 0)
                return max(timing.endTime, timing.syllableEndTime, timing.wordEndTime) + span * 0.55 + 1
            }.max() ?? 0
        }

        func phase(at time: TimeInterval, reduced: Bool) -> AMKaraokeGlyphState.State {
            if timings.isEmpty { return .init(reveal: 1, lift: 0, emphasis: 0, glow: 0) }
            if time < begin { return .init(reveal: 0, lift: 0, emphasis: 0, glow: 0) }
            if time > finish { return .init(reveal: 1, lift: reduced ? 0 : 1, emphasis: 0, glow: 0) }
            let states = timings.map { AMKaraokeGlyphState.state(timing: $0, at: time) }
            return .init(
                reveal: states.map(\.reveal).reduce(0, +) / Double(states.count),
                lift: reduced ? 0 : (states.map(\.lift).max() ?? 0),
                emphasis: reduced ? 0 : (states.map(\.emphasis).max() ?? 0),
                glow: reduced ? 0 : (states.map(\.glow).max() ?? 0)
            )
        }
    }

    final class GlowCache {
        struct Glow { let image: CGImage; let rect: CGRect }
        private var built = false
        private var value: Glow?

        func glow(for tile: Tile, blur: CGFloat, scale: CGFloat, color: CGColor) -> Glow? {
            if built { return value }
            built = true
            let pad = ceil(blur * 1.5 * scale)
            let width = Int(ceil(tile.rect.width * scale) + pad * 2)
            let height = Int(ceil(tile.rect.height * scale) + pad * 2)
            guard width > 0, height > 0, width < 8192, height < 8192,
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            bitmap.setShadow(offset: .zero, blur: blur * scale, color: color)
            bitmap.draw(tile.image, in: CGRect(x: pad, y: pad, width: CGFloat(tile.image.width),
                                               height: CGFloat(tile.image.height)))
            guard let image = bitmap.makeImage() else { return nil }
            let inset = pad / scale
            value = Glow(image: image, rect: tile.rect.insetBy(dx: -inset, dy: -inset))
            return value
        }
    }

    private var lastPhases: [SIMD4<Int16>] = []
    private var cachedScale: CGFloat = 0
    private var tiles: [Tile] = []
    private var cachedBounds: CGRect = .null
    private var attributed: NSAttributedString?
    private var timing: [AMLyricTimingAttribute] = []
    private var ranges: [NSRange] = []
    private var size: CGFloat = 0
    private var glowColor: CGColor = CGColor(gray: 1, alpha: 1)

    mutating func update(line: LyricLine, words: [LyricWord], segments: [RubySegment],
                         style: RubyAttributedString.Style, glowColor: CGColor) {
        attributed = RubyAttributedString.make(segments, style: style)
        size = style.size
        self.glowColor = glowColor
        cachedBounds = .null
        tiles = []
        let joined = words.map(\.text).joined()
        let source = AMTimedLyricTextBuilder.attributes(from: words.map {
            AMLyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        })
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        if joined == line.text {
            timing = source
        } else if joined.trimmingCharacters(in: .whitespacesAndNewlines) == line.text {
            timing = Array(source.dropFirst(leading).prefix(line.text.count))
        } else {
            timing = []
        }
        ranges = []
        var location = 0
        for segment in segments {
            let pieces = segment.ruby == nil ? segment.text.map(String.init) : [segment.text]
            for piece in pieces {
                let length = (piece as NSString).length
                ranges.append(NSRange(location: location, length: length))
                location += length
            }
        }
    }

    mutating func invalidatedRect(at time: TimeInterval) -> CGRect? {
        let reduced = UIAccessibility.isReduceMotionEnabled
        let phases = tiles.map { tile in
            let state = tile.phase(at: time, reduced: reduced)
            return SIMD4<Int16>([state.reveal, state.lift, state.emphasis, state.glow]
                .map { Int16(($0 * 128).rounded()) })
        }
        guard lastPhases.count == phases.count else {
            lastPhases = phases
            return tiles.isEmpty ? nil : cachedBounds.insetBy(dx: -size, dy: -size)
        }
        var dirty = CGRect.null
        for index in phases.indices where phases[index] != lastPhases[index] {
            dirty = dirty.union(paintedRect(tiles[index]))
        }
        lastPhases = phases
        return dirty.isNull ? nil : dirty.integral
    }

    private func paintedRect(_ tile: Tile) -> CGRect {
        tile.rect.insetBy(dx: -(size * 0.38 + tile.rect.width * 0.04 + 2),
                          dy: -(size * 0.37 + tile.rect.height * 0.04 + 2))
    }

    mutating func draw(in bounds: CGRect, context: CGContext, at time: TimeInterval, scale tileScale: CGFloat = 2) {
        guard let attributed, bounds.width > 0, bounds.height > 0 else { return }
        if cachedBounds != bounds || cachedScale != tileScale {
            cachedBounds = bounds
            cachedScale = tileScale
            lastPhases = []
            tiles = makeTiles(attributed, bounds: bounds, scale: tileScale)
        }
        guard !tiles.isEmpty else {
            RubyAttributedString.draw(attributed, in: bounds, context: context)
            return
        }
        let reduced = UIAccessibility.isReduceMotionEnabled
        let clip = context.boundingBoxOfClipPath
        for tile in tiles where paintedRect(tile).intersects(clip) {
            let state = tile.phase(at: time, reduced: reduced)
            context.saveGState()
            let scale = 1 + CGFloat(state.emphasis) * 0.075
            context.translateBy(x: tile.rect.midX, y: tile.rect.midY + CGFloat(state.lift) * size * 0.065)
            context.scaleBy(x: scale, y: scale)
            let rect = CGRect(x: -tile.rect.width / 2, y: -tile.rect.height / 2,
                              width: tile.rect.width, height: tile.rect.height)
            context.setAlpha(0.28)
            context.draw(tile.image, in: rect)
            if state.reveal > 0 {
                let glow = state.glow > 0.004
                    ? tile.glow.glow(for: tile, blur: size * 0.24, scale: tileScale, color: glowColor) : nil
                let glowRect = glow.map {
                    CGRect(x: $0.rect.minX - tile.rect.midX, y: $0.rect.minY - tile.rect.midY,
                           width: $0.rect.width, height: $0.rect.height)
                }
                if state.reveal >= 1 {
                    if let glow, let glowRect {
                        context.setAlpha(CGFloat(state.glow * 0.65))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                } else {
                    context.setAlpha(1)
                    context.beginTransparencyLayer(in: glowRect ?? rect, auxiliaryInfo: nil)
                    if let glow, let glowRect {
                        context.setAlpha(CGFloat(state.glow * 0.65))
                        context.draw(glow.image, in: glowRect)
                    }
                    context.setAlpha(1)
                    context.draw(tile.image, in: rect)
                    context.setBlendMode(.destinationIn)
                    let feather = min(rect.width * 0.45, size * 0.22)
                    let front = rect.minX - feather + (rect.width + 2 * feather) * state.reveal
                    context.drawLinearGradient(Self.wipeGradient,
                        start: CGPoint(x: front - feather, y: 0), end: CGPoint(x: front + feather, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                    context.endTransparencyLayer()
                }
            }
            context.restoreGState()
        }
    }

    private static let wipeGradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceGray(),
        colors: [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray,
        locations: [0, 1])!

    private func makeTiles(_ string: NSAttributedString, bounds: CGRect, scale: CGFloat) -> [Tile] {
        let fitted = RubyAttributedString.fittedSize(string, width: bounds.width)
        let height = max(bounds.height, ceil(fitted.height))
        let width = bounds.width
        guard width.isFinite, height.isFinite, width < 8192, height < 16384,
              let bitmap = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.textMatrix = .identity
        let framesetter = CTFramesetterCreateWithAttributedString(string)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0),
            CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil), nil)
        CTFrameDraw(frame, bitmap)
        guard let image = bitmap.makeImage() else { return [] }
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        var characterRanges: [NSRange] = []
        var offset = 0
        for character in string.string {
            let length = String(character).utf16.count
            characterRanges.append(NSRange(location: offset, length: length))
            offset += length
        }
        var result: [Tile] = []
        var top = height
        for (index, line) in lines.enumerated() {
            let origin = origins[index]
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = index == lines.count - 1 ? 0 : max(0, origin.y - descent - 1)
            let lineRange = CTLineGetStringRange(line)
            let nsLine = NSRange(location: lineRange.location, length: lineRange.length)
            for range in ranges {
                let intersection = NSIntersectionRange(range, nsLine)
                guard intersection.length > 0,
                      !(string.string as NSString).substring(with: intersection).allSatisfy(\.isWhitespace) else { continue }
                let first = CTLineGetOffsetForStringIndex(line, intersection.location, nil) + origin.x
                let last = CTLineGetOffsetForStringIndex(line, NSMaxRange(intersection), nil) + origin.x
                let left = max(0, floor(min(first, last) * scale))
                let right = min(CGFloat(image.width), ceil(max(first, last) * scale))
                let crop = CGRect(x: left, y: floor((height - top) * scale),
                                  width: right - left, height: ceil((top - bottom) * scale))
                guard crop.width > 0, crop.height > 0, let piece = image.cropping(to: crop) else { continue }
                let indices = characterRanges.indices.filter {
                    NSIntersectionRange(characterRanges[$0], intersection).length > 0
                }
                let times = indices.compactMap { $0 < timing.count ? timing[$0] : nil }
                result.append(Tile(image: piece,
                    rect: CGRect(x: bounds.minX + crop.minX / scale, y: bounds.maxY - crop.maxY / scale,
                                 width: crop.width / scale, height: crop.height / scale), timings: times))
            }
            top = bottom
        }
        return result
    }
}

// MARK: - Visual State & Pure Math Helpers

private struct AMLyricSyllable: Hashable, Sendable {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
}

private struct AMLyricTimingAttribute: Hashable, Sendable {
    let startTime: TimeInterval
    let endTime: TimeInterval
    let syllableStartTime: TimeInterval
    let syllableEndTime: TimeInterval
    let characterIndex: Int
    let characterCount: Int
    let wordStartTime: TimeInterval
    let wordEndTime: TimeInterval
    let wordCharacterIndex: Int
    let wordCharacterCount: Int
    let usesWordTimingForLongTone: Bool
    let isWhitespace: Bool
}

private enum AMKaraokeGlyphState {
    struct State {
        let reveal: Double
        let lift: Double
        let emphasis: Double
        let glow: Double
    }

    static func state(timing: AMLyricTimingAttribute, at time: TimeInterval) -> State {
        guard !timing.isWhitespace else { return State(reveal: time >= timing.startTime ? 1 : 0, lift: 0, emphasis: 0, glow: 0) }
        let reveal = AMLyricHighlightReveal.progress(playbackTime: time, timing: timing, durationThreshold: 0.95)
        let progress = min(1, max(0, (time - timing.startTime) / max(0.001, timing.endTime - timing.startTime + 0.32)))
        let lift = progress * progress * (3 - 2 * progress)
        let emphasis = AMLyricLongToneEmphasis.state(playbackTime: time, timing: timing, durationThreshold: 0.95)
        let attack = min(1, max(0, (time - timing.startTime) / 0.12))
        let tail = min(1, max(0, 1 - (time - timing.endTime) / 0.55))
        return State(reveal: reveal, lift: lift,
                     emphasis: emphasis.envelope * emphasis.expansionAmount,
                     glow: max(emphasis.envelope * emphasis.glowAmount, attack * tail * 0.48))
    }
}

private enum AMLyricHighlightReveal {
    static func progress(playbackTime: TimeInterval, timing: AMLyricTimingAttribute, durationThreshold: TimeInterval) -> Double {
        let finishDuration: TimeInterval = 0.16
        let attackDuration: TimeInterval = 0.3
        let duration = timing.endTime - timing.startTime
        let raw: Double
        if playbackTime < timing.startTime { raw = 0 }
        else if playbackTime >= timing.endTime || duration <= 0 { raw = 1 }
        else { raw = min(max((playbackTime - timing.startTime) / duration, 0), 1) }

        let regular = smootherStep(raw)
        guard duration > attackDuration + finishDuration,
              AMLyricLongToneEmphasis.isLongTone(timing: timing, durationThreshold: durationThreshold) else {
            return regular
        }
        let elapsed = max(playbackTime - timing.startTime, 0)
        let attack = smootherStep(elapsed / attackDuration)
        let release = smootherStep((playbackTime - (timing.endTime - finishDuration)) / finishDuration)
        return min(max(0.82 * attack + 0.08 * raw + 0.10 * release, 0), 1)
    }

    private static func smootherStep(_ value: Double) -> Double {
        let p = min(max(value, 0), 1)
        return p * p * p * (p * (p * 6 - 15) + 10)
    }
}

private enum AMLyricLongToneEmphasis {
    struct State {
        let envelope: Double
        let expansionAmount: Double
        let glowAmount: Double
        static let inactive = State(envelope: 0, expansionAmount: 0, glowAmount: 0)
    }

    static func isLongTone(timing: AMLyricTimingAttribute, durationThreshold: TimeInterval) -> Bool {
        guard !timing.isWhitespace else { return false }
        let start = timing.usesWordTimingForLongTone ? timing.wordStartTime : timing.syllableStartTime
        let end = timing.usesWordTimingForLongTone ? timing.wordEndTime : timing.syllableEndTime
        return max(end - start, 0) >= max(durationThreshold, 0)
    }

    static func state(playbackTime: TimeInterval, timing: AMLyricTimingAttribute, durationThreshold: TimeInterval) -> State {
        guard !timing.isWhitespace else { return .inactive }
        let start = timing.usesWordTimingForLongTone ? timing.wordStartTime : timing.syllableStartTime
        let end = timing.usesWordTimingForLongTone ? timing.wordEndTime : timing.syllableEndTime
        let index = timing.usesWordTimingForLongTone ? timing.wordCharacterIndex : timing.characterIndex
        let count = max(1, timing.usesWordTimingForLongTone ? timing.wordCharacterCount : timing.characterCount)
        let duration = max(end - start, 0)
        guard duration >= max(durationThreshold, 0) else { return .inactive }

        let clampedIndex = min(max(index, 0), count - 1)
        let stagger = count > 1 ? duration * 0.55 * Double(clampedIndex) / Double(count - 1) : 0
        let animDuration = max(duration, 1.0)
        let p = min(max((playbackTime - start - stagger) / animDuration, 0), 1)
        let env = p <= 0.5 ? smootherStep(p / 0.5) : (1 - smootherStep((p - 0.5) / 0.5))
        let strength = smootherStep((duration - durationThreshold) / max(0.001, 2.8 - durationThreshold))
        return State(
            envelope: env,
            expansionAmount: 0.7 + (1.0 - 0.7) * strength,
            glowAmount: 0.32 + (0.7 - 0.32) * strength
        )
    }

    private static func smootherStep(_ value: Double) -> Double {
        let p = min(max(value, 0), 1)
        return p * p * p * (p * (p * 6 - 15) + 10)
    }
}

@MainActor
private enum AMTimedLyricTextBuilder {
    private static var cache: [[AMLyricSyllable]: [AMLyricTimingAttribute]] = [:]

    static func attributes(from syllables: [AMLyricSyllable]) -> [AMLyricTimingAttribute] {
        if let cached = cache[syllables] { return cached }
        let characters = timedCharacters(from: syllables)
        let source = characters.map(\.text).joined()
        var wordTimings = characters.map {
            (start: $0.startTime, end: $0.endTime, index: 0, count: 1, usesWord: false)
        }
        for range in blockRanges(in: source) {
            guard range.lowerBound >= characters.startIndex, range.upperBound <= characters.endIndex,
                  range.lowerBound < range.upperBound else { continue }
            let timed = range.filter { !characters[$0].isWhitespace }
            guard let start = timed.map({ characters[$0].startTime }).min(),
                  let end = timed.map({ characters[$0].endTime }).max() else { continue }
            let pos = Dictionary(uniqueKeysWithValues: timed.enumerated().map { ($0.element, $0.offset) })
            let latinWord = timed.count > 1 && timed.allSatisfy { characters[$0].isLatinLetter }
            for i in range {
                wordTimings[i] = (start, end, pos[i] ?? max(timed.count - 1, 0), max(timed.count, 1), latinWord)
            }
        }
        let result = characters.enumerated().map { i, ch in
            let w = wordTimings[i]
            return AMLyricTimingAttribute(
                startTime: ch.startTime, endTime: ch.endTime,
                syllableStartTime: ch.syllableStartTime, syllableEndTime: ch.syllableEndTime,
                characterIndex: ch.characterIndex, characterCount: ch.characterCount,
                wordStartTime: w.start, wordEndTime: w.end,
                wordCharacterIndex: w.index, wordCharacterCount: w.count,
                usesWordTimingForLongTone: w.usesWord, isWhitespace: ch.isWhitespace
            )
        }
        if cache.count >= 256, let first = cache.keys.first { cache.removeValue(forKey: first) }
        cache[syllables] = result
        return result
    }

    private struct TimedChar {
        let text: String
        let startTime: TimeInterval
        let endTime: TimeInterval
        let syllableStartTime: TimeInterval
        let syllableEndTime: TimeInterval
        let characterIndex: Int
        let characterCount: Int
        var isWhitespace: Bool { text.allSatisfy(\.isWhitespace) }
        var isLatinLetter: Bool {
            !text.isEmpty && text.unicodeScalars.allSatisfy { (65...90).contains($0.value) || (97...122).contains($0.value) }
        }
    }

    private static func timedCharacters(from syllables: [AMLyricSyllable]) -> [TimedChar] {
        syllables.flatMap { syl -> [TimedChar] in
            let chars = Array(syl.text)
            guard !chars.isEmpty else { return [] }
            let dur = max(syl.endTime - syl.startTime, 0)
            let per = dur / Double(chars.count)
            return chars.enumerated().map { idx, ch in
                let st = syl.startTime + Double(idx) * per
                let en = idx == chars.count - 1 ? max(syl.endTime, st) : st + per
                return TimedChar(text: String(ch), startTime: st, endTime: en,
                                 syllableStartTime: syl.startTime, syllableEndTime: syl.endTime,
                                 characterIndex: idx, characterCount: chars.count)
            }
        }
    }

    private static func blockRanges(in text: String) -> [Range<Int>] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var raw: [Range<Int>] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { r, _ in
            let lo = text.distance(from: text.startIndex, to: r.lowerBound)
            let hi = text.distance(from: text.startIndex, to: r.upperBound)
            if lo < hi { raw.append(lo..<hi) }
            return true
        }
        return raw.isEmpty ? [0..<text.count] : raw
    }
}
#endif
