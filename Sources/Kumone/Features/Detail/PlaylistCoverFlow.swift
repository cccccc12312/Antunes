import SwiftUI
#if os(iOS)
import CoreMotion
#endif

#if os(iOS) || os(macOS)

/// 横屏歌单的 Cover Flow。
///
/// 几何、姿态、反光、滑动手感照搬参考实现：中间那张正对观众，两侧依次转向并互相遮挡，
/// 拖动时逐帧跟手，松手后临界阻尼弹簧收到整数张；封面下方是镜像反光，标题跟着
/// 居中的那一张实时切换。它铺满整页，底栏与迷你播放器叠在上面不动。
struct CoverFlowStripItem: Identifiable, Equatable {
    let id: String
    let coverURL: URL?
    let title: String
    let subtitle: String
}

/// Where each cover stands, in multiples of the cover's side.
///
/// After the classic Cover Flow: the centered cover faces the viewer, the rest
/// turn towards it and overlap. Interpolating one slot in between keeps every
/// position continuous while the row is dragged.
struct CoverFlowGeometry: Equatable {
    static let reflectionRatio: CGFloat = 0.42
    private static let sideAngle: Double = 66
    private static let sideScale: CGFloat = 0.9
    private static let firstGap: CGFloat = 0.62
    private static let step: CGFloat = 0.25
    private static let perspective: CGFloat = 0.24

    let side: CGFloat
    let center: CGPoint
    /// Covers that can be seen on each side of the centered one.
    let reach: Int

    private init(side: CGFloat, center: CGPoint, reach: Int) {
        self.side = side
        self.center = center
        self.reach = reach
    }

    static let captionGap: CGFloat = 14

    init(size: CGSize, fitsSafariBars: Bool = false) {
        if fitsSafariBars {
            // The caption sits over the reflection. Reserve the taller of the two,
            // including the 1pt seam, and center the entire visible stack.
            let margin = min(18, size.height * 0.06)
            let available = max(1, size.height - 2 * margin)
            let captionHeight = Self.captionGap + 21 + 3 + 16
            let reflectedSide = (available - 1) / (1 + Self.reflectionRatio)
            side = max(1, min(size.width * 0.46, reflectedSide, available - captionHeight))
            let belowCover = max(captionHeight, 1 + side * Self.reflectionRatio)
            center = CGPoint(x: size.width / 2, y: (size.height - belowCover) / 2)
        } else {
            side = max(60, min(size.height * 0.66, size.width * 0.46))
            center = CGPoint(x: size.width / 2, y: max(side / 2 + 8, size.height * 0.46))
        }
        let slots = (size.width / 2 / side - Self.firstGap) / Self.step
        reach = max(2, Int(slots.rounded(.up)) + 2)
    }

    func x(_ distance: CGFloat) -> CGFloat {
        let near = min(1, max(-1, distance))
        return (near * Self.firstGap + (distance - near) * Self.step) * side
    }

    /// The finger's travel that moves the row by one cover.
    var dragStep: CGFloat { side * 0.42 }

    func dimming(_ distance: CGFloat) -> Double {
        let distance = abs(distance)
        return Double(min(0.6, min(1, distance) * 0.16 + max(0, distance - 1) * 0.05))
    }

    /// The turn about the cover's own center; the reflection below it follows.
    func pose(_ distance: CGFloat) -> CATransform3D {
        let near = min(1, max(-1, distance))
        let scale = 1 - abs(near) * (1 - Self.sideScale)
        let angle = -Double(near) * Self.sideAngle
        var turn = CATransform3DIdentity
        turn.m34 = -Self.perspective / side
        turn = CATransform3DRotate(turn, angle * .pi / 180, 0, 1, 0)
        return CATransform3DScale(turn, scale, scale, 1)
    }

    /// The same turn for a view drawn from its top left corner.
    func transform(_ distance: CGFloat) -> CATransform3D {
        let toOrigin = CATransform3DMakeTranslation(-side / 2, -side / 2, 0)
        let back = CATransform3DMakeTranslation(side / 2, side / 2, 0)
        return CATransform3DConcat(CATransform3DConcat(toOrigin, pose(distance)), back)
    }

    /// 整块（封面、反光、标题）一起下移，用于给顶部标题让位。
    func shifted(y: CGFloat) -> CoverFlowGeometry {
        guard y != 0 else { return self }
        return CoverFlowGeometry(side: side, center: CGPoint(x: center.x, y: center.y + y), reach: reach)
    }

    /// The covers worth drawing around `position`.
    func visible(around position: CGFloat, count: Int) -> Range<Int> {
        guard count > 0 else { return 0..<0 }
        let middle = min(count - 1, max(0, Int(position.rounded())))
        return max(0, middle - reach)..<min(count, middle + reach + 1)
    }
}

/// The polished floor the row stands on: black in dark mode, white in light.
enum CoverFlowReflection {
    static let stops: [(opacity: Double, location: Double)] = [(0.55, 0), (0.9, 0.55), (1, 1)]

    static func floor(_ scheme: ColorScheme) -> CGFloat { scheme == .dark ? 0 : 1 }

    /// A cover still loading, a step off the floor.
    static func placeholder(floor: CGFloat) -> CGFloat { floor < 0.5 ? 0.14 : 0.88 }
}

struct CoverFlowCaption: View {
    let title: String
    let subtitle: String
    @Environment(\.colorScheme) private var colorScheme

    static func ink(floor: CGFloat) -> (title: Double, subtitle: Double) {
        floor < 0.5 ? (1, 0.65) : (0, 0.4)
    }

    var body: some View {
        let floor = CoverFlowReflection.floor(colorScheme)
        let ink = Self.ink(floor: floor)
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color(white: ink.title))
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Color(white: ink.subtitle))
        }
        .lineLimit(1)
        .shadow(color: Color(white: floor).opacity(0.8), radius: 4)
    }
}

struct PlaylistCoverFlow: View {
    let items: [CoverFlowStripItem]
    let playingID: String?
    /// Kept free below the row for floating controls.
    var bottomInset: CGFloat = 0
    /// 整排封面往下挪的像素：顶部要留给歌单名和导航按钮。
    var topInset: CGFloat = 0
    var fitsSafariBars = false
    /// 「定位当前歌曲」：id 指向哪一首，整排就滚到那一首；nonce 每次点击自增，
    /// 这样连点同一首也能重新触发（只比 id 的话第二次点击不会变）。
    var focusID: String?
    var focusNonce: Int = 0
    /// The centered cover. Told rather than bound, so passing covers redraws only this view.
    var onFocus: (String) -> Void = { _ in }
    var onOpen: (CoverFlowStripItem) -> Void = { _ in }

    @State private var selection: String?
    @State private var selectedIndex = 0
    @GestureState private var isTouching = false
    @State private var position: CGFloat = 0
    @State private var motion = CoverFlowMotion()
    @State private var dragOrigin: CGFloat?
    @State private var pendingFollow = false
    @State private var autoReturnTask: Task<Void, Never>?
    #if os(iOS)
    @StateObject private var deviceTilt = CoverFlowDeviceTilt()
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var floor: CGFloat { CoverFlowReflection.floor(colorScheme) }

    var body: some View {
        GeometryReader { proxy in
            let available = CGSize(width: proxy.size.width, height: max(1, proxy.size.height - bottomInset - topInset))
            let geometry = CoverFlowGeometry(size: available, fitsSafariBars: fitsSafariBars)
                .shifted(y: topInset)
            ZStack(alignment: .top) {
                CoverFlowStage(position: position, items: items, geometry: geometry, motion: motion, floor: floor, onTap: tap)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                    #if os(iOS)
                    .rotation3DEffect(.degrees(reduceMotion ? 0 : deviceTilt.yaw), axis: (x: 0, y: 1, z: 0), perspective: 0.35)
                    .rotation3DEffect(.degrees(reduceMotion ? 0 : deviceTilt.pitch), axis: (x: 1, y: 0, z: 0), perspective: 0.35)
                    #endif
                caption
                    .frame(maxWidth: max(0, proxy.size.width - 160))
                    .padding(.top, geometry.center.y + geometry.side / 2 + CoverFlowGeometry.captionGap)
                    .allowsHitTesting(false)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .gesture(drag(geometry))
        }
        .background(Color(white: floor))
        .clipped()
        .onAppear {
            place()
            #if os(iOS)
            if !reduceMotion { deviceTilt.start() }
            #endif
        }
        .onDisappear {
            autoReturnTask?.cancel()
            autoReturnTask = nil
            #if os(iOS)
            deviceTilt.stop()
            #endif
        }
        #if os(iOS)
        .onChange(of: reduceMotion) { reduced in
            if reduced { deviceTilt.stop() } else { deviceTilt.start() }
        }
        #endif
        .onChange(of: isTouching) { touching in
            // A cancelled touch never reports its end.
            guard !touching, dragOrigin != nil else { return }
            DispatchQueue.main.async {
                guard dragOrigin != nil else { return }
                dragOrigin = nil
                settle(velocity: 0)
            }
        }
        .onChange(of: items) { newItems in place(in: newItems) }
        .onChange(of: playingID) { newID in followPlayback(to: newID) }
        .onChange(of: focusNonce) { _ in
            guard let id = focusID, let index = items.firstIndex(where: { $0.id == id }) else { return }
            move(to: CGFloat(index))
        }
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            move(to: motion.target.rounded() + (direction == .increment ? 1 : -1))
        }
    }

    private var selected: CoverFlowStripItem? { items.indices.contains(selectedIndex) ? items[selectedIndex] : items.first }

    /// Follows the row frame by frame, coasting included, naming each cover as it passes
    /// the center rather than the one the coast will end on.
    private var caption: some View {
        CoverFlowLiveCaption(position: position, items: items)
            .accessibilityElement(children: .combine)
    }

    private var lastIndex: CGFloat { CGFloat(max(0, items.count - 1)) }

    private func place(in sourceItems: [CoverFlowStripItem]? = nil) {
        let list = sourceItems ?? items
        guard dragOrigin == nil else { pendingFollow = true; return }
        let start = list.contains(where: { $0.id == playingID }) ? playingID : selection
        let index = list.firstIndex { $0.id == start } ?? 0

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { position = CGFloat(index) }
        motion.rest(at: CGFloat(index))
        publish(CGFloat(index), in: list)
    }

    private func tap(_ index: Int) {
        guard items.indices.contains(index) else { return }
        AppTouchFeedback.perform()
        if abs(motion.presented - CGFloat(index)) < 0.5 { onOpen(items[index]) } else {
            move(to: CGFloat(index))
            scheduleAutoReturnToPlaying()
        }
    }

    private func drag(_ geometry: CoverFlowGeometry) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                autoReturnTask?.cancel()
                let origin = dragOrigin ?? motion.presented
                if dragOrigin == nil { motion.prepareFeedback() }
                dragOrigin = origin
                follow(origin - value.translation.width / geometry.dragStep)
            }
            .onEnded { value in
                dragOrigin = nil
                // SwiftUI predicts a quarter second ahead of the release.
                settle(velocity: -(value.predictedEndTranslation.width - value.translation.width) / geometry.dragStep / 0.25)
                scheduleAutoReturnToPlaying()
            }
    }

    private func scheduleAutoReturnToPlaying() {
        autoReturnTask?.cancel()
        guard let targetID = playingID, items.contains(where: { $0.id == targetID }) else { return }
        autoReturnTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, dragOrigin == nil, let currentID = playingID,
                  let idx = items.firstIndex(where: { $0.id == currentID }),
                  abs(motion.presented - CGFloat(idx)) >= 0.5 else { return }
            followPlayback(to: currentID)
        }
    }

    /// Past either end the row follows reluctantly.
    private func follow(_ next: CGFloat) {
        let bounded = min(lastIndex, max(0, next))
        let target = bounded + (next - bounded) * 0.25
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { position = target }
        motion.jump(to: target)
        motion.tick(count: items.count)
        publish(target)
    }

    /// Coasts to the cover the release speed reaches.
    private func followPlayback(to targetID: String? = nil) {
        let id = targetID ?? playingID
        guard let id, let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard dragOrigin == nil else { pendingFollow = true; return }
        let target = CGFloat(index)
        // 切歌当帧主线程同时在刷新底栏、歌词与封面缓存，延迟到下一帧再启动平滑曲线，
        // 避免动画前段被主线程吞掉造成按帧跳动；必须用本次传入的新 target，不读旧结构体捕获的 playingID。
        DispatchQueue.main.async {
            guard dragOrigin == nil else { pendingFollow = true; return }
            move(to: target, velocity: 0, autoFollow: true)
        }
    }

    private func settle(velocity: CGFloat) {
        if pendingFollow {
            pendingFollow = false
            if items.contains(where: { $0.id == playingID }) { followPlayback(); return }
        }
        let from = motion.presented
        move(to: (from + velocity * 0.22).rounded(), velocity: velocity)
    }

    private func move(to target: CGFloat, velocity: CGFloat = 0, autoFollow: Bool = false) {
        let target = min(lastIndex, max(0, target))
        let from = dragOrigin != nil ? motion.presented : position
        motion.target = target
        motion.suppressHaptics = autoFollow
        publish(target)
        if reduceMotion {
            follow(target)
            return
        }
        let distance = target - from
        guard abs(distance) > 0.001 else {
            position = target
            motion.rest(at: target)
            return
        }
        if autoFollow {
            // 切歌自动跟随：平滑缓入缓出曲线，时长随跨度自适应（0.52s ~ 0.78s），无过冲。
            let duration = min(0.78, max(0.52, 0.44 + Double(abs(distance)) * 0.08))
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)) {
                position = target
            }
            return
        }
        // Critically damped, so the row never swings past its cover.
        let frequency: Double = abs(distance) > 4 ? 7 : 10
        let initial = max(-frequency, min(frequency, Double(velocity / distance)))
        withAnimation(.interpolatingSpring(mass: 1, stiffness: frequency * frequency, damping: 2 * frequency, initialVelocity: initial)) {
            position = target
        }
    }

    private func publish(_ position: CGFloat, in sourceItems: [CoverFlowStripItem]? = nil) {
        let list = sourceItems ?? items
        guard !list.isEmpty else { return }
        let index = min(list.count - 1, max(0, Int(position.rounded())))
        let id = list[index].id
        if selectedIndex != index { selectedIndex = index }
        guard selection != id else { return }
        selection = id
        onFocus(id)
    }
}

/// The caption of whichever cover is centered this frame. Animatable like the row, so a
/// coast that moves the row moves the caption through the same covers at the same time.
private struct CoverFlowLiveCaption: View, Animatable {
    var position: CGFloat
    let items: [CoverFlowStripItem]

    var animatableData: CGFloat {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        if !items.isEmpty {
            let item = items[min(items.count - 1, max(0, Int(position.rounded())))]
            CoverFlowCaption(title: item.title, subtitle: item.subtitle)
        }
    }
}

/// What the row shows this frame; a new touch takes over from here.
final class CoverFlowMotion {
    var presented: CGFloat = 0
    var target: CGFloat = 0
    var suppressHaptics = false
    private var ticker = CoverFlowTicker()
    #if os(iOS)
    /// Made on first use; SwiftUI builds and drops many of these.
    private var lastTick: CFTimeInterval = 0
    #endif

    func jump(to position: CGFloat) {
        presented = position
        target = position
    }

    /// Nothing is felt when the row is merely laid out.
    func rest(at position: CGFloat) {
        jump(to: position)
        ticker.index = Int(position.rounded())
    }

    /// The row as drawn this frame, under the finger or coasting.
    func show(_ position: CGFloat, count: Int) {
        presented = position
        tick(count: count)
    }

    func tick(count: Int) {
        guard ticker.passes(presented, count: count) else { return }
        guard !suppressHaptics else { return }
        #if os(iOS)
        // A fast coast keeps single clicks apart instead of one long buzz.
        let now = CACurrentMediaTime()
        guard now - lastTick > 0.035 else { return }
        lastTick = now
        DispatchQueue.main.async {
            AppTouchFeedback.perform()
            AppTouchFeedback.prepare()
        }
        #endif
    }

    @MainActor func prepareFeedback() {
        #if os(iOS)
        AppTouchFeedback.prepare()
        #endif
    }
}

/// Tells when a cover passes the center. A finger resting between two covers does not repeat it.
struct CoverFlowTicker {
    var index = 0

    mutating func passes(_ position: CGFloat, count: Int) -> Bool {
        guard count > 0, abs(position - CGFloat(index)) > 0.55 else { return false }
        let next = min(count - 1, max(0, Int(position.rounded())))
        guard next != index else { return false }
        index = next
        return true
    }
}

private struct CoverFlowStage: View, Animatable {
    var position: CGFloat
    let items: [CoverFlowStripItem]
    let geometry: CoverFlowGeometry
    let motion: CoverFlowMotion
    let floor: CGFloat
    let onTap: (Int) -> Void

    var animatableData: CGFloat {
        get { position }
        set {
            position = newValue
            motion.show(newValue, count: items.count)
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(entries, id: \.item.id) { entry in
                let distance = CGFloat(entry.index) - position
                CoverFlowCover(item: entry.item, side: geometry.side, floor: floor)
                    .equatable()
                    .overlay(Color(white: floor).opacity(geometry.dimming(distance)).allowsHitTesting(false))
                    // Touches go through the turn as well, so overlapping covers take their own.
                    .contentShape(Rectangle())
                    .onTapGesture { onTap(entry.index) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: "\(entry.item.title), \(entry.item.subtitle)"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onTap(entry.index) }
                    .projectionEffect(ProjectionTransform(geometry.transform(distance)))
                    .offset(x: geometry.center.x - geometry.side / 2 + geometry.x(distance),
                            y: geometry.center.y - geometry.side / 2)
                    .zIndex(-Double(abs(distance)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var entries: [(index: Int, item: CoverFlowStripItem)] {
        geometry.visible(around: position, count: items.count).map { ($0, items[$0]) }
    }
}

/// A cover standing on a dark, polished floor. Only its transform changes while
/// the row moves.
private struct CoverFlowCover: View, Equatable {
    let item: CoverFlowStripItem
    let side: CGFloat
    let floor: CGFloat

    var body: some View {
        VStack(spacing: 1) {
            face
            Color(white: floor)
                .frame(width: side, height: side * CoverFlowGeometry.reflectionRatio)
                .overlay(alignment: .top) { face.scaleEffect(x: 1, y: -1) }
                .overlay {
                    LinearGradient(stops: CoverFlowReflection.stops.map {
                                       .init(color: Color(white: floor).opacity($0.opacity), location: $0.location)
                                   },
                                   startPoint: .top, endPoint: .bottom)
                }
                .clipped()
                .allowsHitTesting(false)
        }
        .frame(width: side)
        .background(Color(white: floor))
    }

    private var face: some View {
        CoverFlowArtwork(url: item.coverURL, side: side, floor: floor)
            .frame(width: side, height: side)
            .clipped()
    }
}

private struct CoverFlowArtwork: View {
    let url: URL?
    let side: CGFloat
    let floor: CGFloat

    var body: some View {
        CachedAsyncImage(url: url, animated: false) {
            ZStack {
                Color(white: CoverFlowReflection.placeholder(floor: floor))
                Image(systemName: "music.note")
                    .font(.system(size: side * 0.2, weight: .medium))
                    .foregroundStyle(Color(white: Double(1 - floor)).opacity(0.25))
            }
        }
    }
}

#if os(iOS)
/// 监听设备角速度，驱动 Cover Flow 封面随设备转动轻微倾斜，停下后自动平滑回正。
@MainActor
private final class CoverFlowDeviceTilt: ObservableObject {
    @Published var yaw: Double = 0
    @Published var pitch: Double = 0
    private let manager = CMMotionManager()
    private var running = false

    func start() {
        guard !running, manager.isDeviceMotionAvailable else { return }
        running = true
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let rate = motion?.rotationRate else { return }
            let targetYaw = max(-7.0, min(7.0, rate.y * 3.2))
            let targetPitch = max(-4.0, min(4.0, -rate.x * 2.0))
            let nextYaw = self.yaw * 0.78 + targetYaw * 0.22
            let nextPitch = self.pitch * 0.78 + targetPitch * 0.22
            self.yaw = abs(nextYaw) < 0.04 ? 0 : nextYaw
            self.pitch = abs(nextPitch) < 0.04 ? 0 : nextPitch
        }
    }

    func stop() {
        guard running else { return }
        running = false
        manager.stopDeviceMotionUpdates()
        yaw = 0
        pitch = 0
    }
}
#endif

#endif
