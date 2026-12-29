import SwiftUI

#if os(iOS)
@MainActor
var legacyPlayerOverlay: Bool {
    if #available(iOS 26.0, *) { return false }
    return UIDevice.current.userInterfaceIdiom == .phone
}

/// Shared geometry and interaction constants for the iPhone Now Playing
/// presentation. Keeping these values together makes the relationship between
/// the drag indicator and the track header explicit and regression-testable.
enum NowPlayingPresentationMetrics {
    /// The compact layout starts at the safe-area edge, which already sits
    /// about 12pt below the Dynamic Island. One additional point produces the
    /// same visible 13pt gap used below the indicator.
    static let dynamicIslandSafeAreaClearance: CGFloat = 12
    static let indicatorTopSpacing: CGFloat = 1
    static let indicatorToHeaderSpacing: CGFloat = 13
    static let indicatorWidth: CGFloat = 44
    static let indicatorHeight: CGFloat = 5
    static let indicatorHitWidth: CGFloat = 180
    static let indicatorHitHeight: CGFloat = 82
    static let landscapeIndicatorHitHeight: CGFloat = 96
    static let controlsRevealHitHeight: CGFloat = 132
    static let controlsTransitionOffset: CGFloat = 30
    static let controlsTransitionScale: CGFloat = 0.97

    /// A strong ease-out lets the lyrics reclaim space immediately, then
    /// settles gently instead of moving at a constant speed.
    static let controlsLayoutAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.38
    )
    /// Motion and opacity deliberately use separate tracks. The spring gives
    /// the controls a restrained pop while the alpha curve fades them in
    /// quickly and eases through the final few percent.
    static let controlsRevealMotionAnimation = Animation.spring(
        response: 0.44,
        dampingFraction: 0.82,
        blendDuration: 0.08
    )
    static let controlsDismissMotionAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.28
    )
    static let controlsFadeInAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.24
    )
    static let controlsFadeOutAnimation = Animation.timingCurve(
        0.16, 1, 0.3, 1,
        duration: 0.18
    )

    /// 左边缘右滑退出：可触发的起始区域宽度与最小水平位移。
    /// 歌词分页是自绘的（NowPlayingLyricsPager），这里保留 44pt 只是为了
    /// 左边缘起手时先判退出、不被翻页吃掉。
    static let edgeSwipeWidth: CGFloat = 44
    static let edgeSwipeDistance: CGFloat = 44

    static let dismissDistance: CGFloat = 110
    static let dismissPrediction: CGFloat = 190
    static let miniPlayerExpandDistance: CGFloat = 28
    static let miniPlayerExpandPrediction: CGFloat = 72
    static let presentationAnimation = Animation.spring(
        response: 0.52,
        dampingFraction: 0.9,
        blendDuration: 0.1
    )

    static var immersiveHeaderTopInset: CGFloat {
        indicatorTopSpacing + indicatorHeight + indicatorToHeaderSpacing
    }

    static var dynamicIslandToIndicatorSpacing: CGFloat {
        dynamicIslandSafeAreaClearance + indicatorTopSpacing
    }

    static func shouldDismiss(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation > dismissDistance || predictedTranslation > dismissPrediction
    }

    static func shouldExpandFromMiniPlayer(
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Bool {
        translation < -miniPlayerExpandDistance
            || predictedTranslation < -miniPlayerExpandPrediction
    }

    /// The system reports no accessory placement while it reparents the view,
    /// both between the expanded and inline tab-bar containers and for several
    /// seconds after the now-playing zoom transition hands the accessory back.
    /// Keep the last placement the system reported through that interval so
    /// returning from now playing doesn't collapse the expanded bar; only fall
    /// back to the compact layout before any placement is known, so a
    /// full-width player cannot be laid out inside the inline container.
    static func shouldUseInlineMiniPlayerLayout(
        placementIsInline: Bool?,
        lastKnownPlacementIsInline: Bool?
    ) -> Bool {
        placementIsInline ?? lastKnownPlacementIsInline ?? true
    }
}

private struct DismissNowPlayingActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

struct NowPlayingDismissDragAction {
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
}

private struct DismissNowPlayingDragActionKey: EnvironmentKey {
    static let defaultValue: NowPlayingDismissDragAction? = nil
}

private struct NowPlayingCustomDismissDragKey: EnvironmentKey {
    static let defaultValue = false
}

private struct PlayerMotionDegradedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 转场/下滑退出期间降级渲染：暂停流光与动态封面，避免每帧
    /// 高成本动态渲染与系统转场抢 GPU 导致重影/卡顿。
    var playerMotionDegraded: Bool {
        get { self[PlayerMotionDegradedKey.self] }
        set { self[PlayerMotionDegradedKey.self] = newValue }
    }
    /// 横竖屏统一：系统 interactive dismissal 可用时不走自绘拖动，
    /// 避免横屏顶栏手势与竖屏系统转场手感不一致。
    var nowPlayingUsesCustomDismissDrag: Bool {
        get { self[NowPlayingCustomDismissDragKey.self] }
        set { self[NowPlayingCustomDismissDragKey.self] = newValue }
    }
    var dismissNowPlayingAction: (() -> Void)? {
        get { self[DismissNowPlayingActionKey.self] }
        set { self[DismissNowPlayingActionKey.self] = newValue }
    }

    var dismissNowPlayingDragAction: NowPlayingDismissDragAction? {
        get { self[DismissNowPlayingDragActionKey.self] }
        set { self[DismissNowPlayingDragActionKey.self] = newValue }
    }
}

/// Owns only presentation mechanics for Now Playing: the drag indicator and
/// interactive dismissal offset. Playback layout and safe areas remain in
/// `NowPlayingView` and SwiftUI's presentation container.
struct IOSNowPlayingPresentation<Content: View>: View {
    private let mode: NowPlayingMode
    private let usesSystemInteractiveDismissal: Bool
    private let dismissAnimation: Animation?
    private let content: Content

    @Binding private var isPresented: Bool
    /// 用 `@State` 持有引用对象而非 `@StateObject`，避免 `offset` 高频变化时
    /// 触发整个 `IOSNowPlayingPresentation` 及播放器 `content` 视图树重建。
    @State private var dragState = NowPlayingDragState()
    @State private var motionDegraded = true
    @State private var degradeResetTask: Task<Void, Never>?

    init(
        isPresented: Binding<Bool>,
        mode: NowPlayingMode,
        usesSystemInteractiveDismissal: Bool = false,
        dismissAnimation: Animation? = NowPlayingPresentationMetrics.presentationAnimation,
        @ViewBuilder content: () -> Content
    ) {
        _isPresented = isPresented
        self.mode = mode
        self.usesSystemInteractiveDismissal = usesSystemInteractiveDismissal
        self.dismissAnimation = dismissAnimation
        self.content = content()
    }

    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            let isInteractive = landscape || (proxy.size.width < 720 && mode != .classic)
            let usesCustomDrag = isInteractive && !usesSystemInteractiveDismissal
            let insets = proxy.safeAreaInsets
            let fullHeight = proxy.size.height + insets.top + insets.bottom
            let phone = UIDevice.current.userInterfaceIdiom == .phone
            let maxCornerRadius = phone ? min(62, fullHeight * 0.14) : 18
            let centerX = (proxy.size.width + insets.trailing - insets.leading) / 2
            let centerY = (proxy.size.height + insets.bottom - insets.top) / 2

            let _ = {
                dragState.usesCustomDrag = usesCustomDrag
                dragState.onDismiss = dismiss
            }()

            ZStack(alignment: .top) {
                content
                    .environment(\.playerMotionDegraded, motionDegraded)
                    .environment(\.dismissNowPlayingAction, dragState.dismissAction)
                    .environment(\.dismissNowPlayingDragAction, dragState.dragAction)
                    .environment(\.nowPlayingUsesCustomDismissDrag, usesCustomDrag)

                if isInteractive {
                    // 压在内容之上：歌词页的横向分页手势在下面，右滑才能稳定退出。
                    edgeSwipeBack.allowsHitTesting(true)
                    if !landscape { dragIndicator(landscape: false) }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background(Color.black.ignoresSafeArea())
            .simultaneousGesture(dismissDegradeProbe)
            .onAppear {
                // 入场 zoom 转场期间先静态渲染，转场完成再启动动态背景。
                motionDegraded = true
                degradeResetTask?.cancel()
                degradeResetTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 380_000_000)
                    if !Task.isCancelled { motionDegraded = false }
                }
            }
            .onChange(of: landscape) { _ in dragState.offset = 0 }
            .onAppear {
                if #unavailable(iOS 17.0), isPresented, dragState.offset != 0 {
                    dragState.offset = 0
                }
            }
            .onChange(of: isPresented) { presented in
                if #unavailable(iOS 17.0), presented, dragState.offset != 0 {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.92)) {
                        dragState.offset = 0
                    }
                }
            }
            // 横屏歌词保持整屏高度。把手单独覆盖在最上层，不参与双栏布局；
            // 把手区域接横屏顶部下滑手势（仅横屏挂载，竖屏走 dragIndicator）。
            .overlay(alignment: .top) {
                if landscape {
                    if usesSystemInteractiveDismissal {
                        // DeepSeek: 横屏 fullScreenCover+zoom 系统 interactive
                        // dismissal 不触发，补自绘顶部下滑：跟手 offset，
                        // 松手直接 dismiss() 让 zoom 接管，不双轨。
                        ZStack(alignment: .top) {
                            Color.clear
                                .frame(maxWidth: .infinity)
                                .frame(height: max(120, NowPlayingPresentationMetrics.landscapeIndicatorHitHeight * 1.5))
                                .contentShape(Rectangle())
                                .gesture(landscapeSystemDismissGesture)
                            dragIndicatorSurface(landscape: true)
                                .allowsHitTesting(false)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("下拉关闭播放页")
                        .accessibilityAction(named: Text("关闭播放页"), dismiss)
                    } else if usesCustomDrag {
                        dragIndicatorSurface(landscape: true)
                            .contentShape(Rectangle())
                            .gesture(
                                landscapeTopDismissGesture(
                                    enabled: isInteractive,
                                    usesCustomDrag: usesCustomDrag
                                )
                            )
                            .accessibilityLabel("下拉关闭播放页")
                            .accessibilityAction(named: Text("关闭播放页"), dismiss)
                    } else {
                        dragIndicatorSurface(landscape: true)
                            .allowsHitTesting(false)
                            .accessibilityLabel("下拉关闭播放页")
                            .accessibilityAction(named: Text("关闭播放页"), dismiss)
                    }
                }
            }
            // 外扩至完整屏幕尺寸（保留内部 content 安全区不变），让硬件加速的 .clipShape
            // 直接按全屏边界裁切圆角，省去全屏 .mask 的离屏渲染；并将拖动偏移隔离在叶子
            // modifier 中，跟手滑动期间零重绘播放器内部视图树。
            .padding(insets)
            .modifier(
                NowPlayingDragEffect(
                    dragState: dragState,
                    landscape: landscape,
                    usesCustomDrag: usesCustomDrag,
                    maxCornerRadius: maxCornerRadius
                )
            )
            .position(x: centerX, y: centerY)
        }
    }

    /// 只观察不消费的下滑探针：检测到下滑退出意图立即降级渲染，
    /// 松手后延时恢复。不拦截系统 interactive dismissal 与歌词滚动。
    private var dismissDegradeProbe: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let dy = value.translation.height
                guard dy > 6, abs(dy) > abs(value.translation.width) * 1.2 else { return }
                degradeResetTask?.cancel()
                if !motionDegraded { motionDegraded = true }
            }
            .onEnded { _ in
                degradeResetTask?.cancel()
                degradeResetTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if !Task.isCancelled { motionDegraded = false }
                }
            }
    }

    /// DeepSeek 横屏系统模式自绘下滑：跟手 offset，松手退出直接
    /// dismiss() 由 zoom 接管；不够则 spring 回弹不瞬跳。
    private var landscapeSystemDismissGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .local)
            .onChanged { value in
                guard isPresented else { return }
                let dy = value.translation.height
                let dx = value.translation.width
                guard dy > 0, dy > abs(dx) * 1.15 else { return }
                dragState.update(dy)
            }
            .onEnded { value in
                guard isPresented else { return }
                let dy = value.translation.height
                let dx = value.translation.width
                let predictedY = value.predictedEndTranslation.height
                let velocity = predictedY - dy
                let verticalIntent = dy > max(10, abs(dx) * 1.2)
                let shouldDismiss = verticalIntent &&
                    (dy > 120 || velocity > 600 || predictedY > 260)
                if shouldDismiss {
                    dismiss()
                } else {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        dragState.offset = 0
                    }
                }
            }
    }

    private func landscapeTopDismissGesture(enabled: Bool, usesCustomDrag: Bool) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .onChanged { value in
                guard enabled, usesCustomDrag, isPresented,
                      value.startLocation.y <= NowPlayingPresentationMetrics.landscapeIndicatorHitHeight else { return }
                let dy = value.translation.height
                guard dy > abs(value.translation.width) * 1.1 else { return }
                dragState.update(dy)
            }
            .onEnded { value in
                guard enabled, isPresented,
                      value.startLocation.y <= NowPlayingPresentationMetrics.landscapeIndicatorHitHeight else { return }
                let dy = value.translation.height
                guard dy > max(10, abs(value.translation.width) * 1.2) else {
                    if usesCustomDrag { dragState.update(0) }
                    return
                }
                dragState.finish(dy, value.predictedEndTranslation.height)
            }
    }

    @ViewBuilder
    private func dragIndicator(landscape: Bool) -> some View {
        if usesSystemInteractiveDismissal {
            dragIndicatorSurface(landscape: landscape)
                .accessibilityLabel("下拉关闭播放页")
                .accessibilityAction(named: Text("关闭播放页"), dismiss)
        } else {
            dragIndicatorSurface(landscape: landscape)
                .contentShape(Rectangle())
                .gesture(dismissGesture)
                .accessibilityLabel("下拉关闭播放页")
                .accessibilityAction(named: Text("关闭播放页"), dismiss)
        }
    }

    private func dragIndicatorSurface(landscape: Bool) -> some View {
        ZStack(alignment: .top) {
            Color.clear

            Capsule()
                .fill(.white.opacity(0.38))
                .frame(
                    width: NowPlayingPresentationMetrics.indicatorWidth,
                    height: NowPlayingPresentationMetrics.indicatorHeight
                )
                .padding(.top, NowPlayingPresentationMetrics.indicatorTopSpacing)
        }
        .frame(
            width: NowPlayingPresentationMetrics.indicatorHitWidth,
            height: landscape ? NowPlayingPresentationMetrics.landscapeIndicatorHitHeight : NowPlayingPresentationMetrics.indicatorHitHeight
        )
        .accessibilityIdentifier("nowPlayingDismissIndicator")
    }

    /// 左边缘右滑退出：播放大页是全屏 cover，系统只提供下拉关闭，
    /// 想从左侧往里划退出得自己接一个窄条手势。只在左边缘 26pt 内生效，
    /// 不影响歌词横向滚动或其它点击。
    private var edgeSwipeBack: some View {
        HStack(spacing: 0) {
            Color.clear
                .frame(width: NowPlayingPresentationMetrics.edgeSwipeWidth)
                .contentShape(Rectangle())
                .gesture(edgeSwipeGesture)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    private var edgeSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                // 必须是「明显向右、且基本水平」的滑动，避免和上下滚动抢手势。
                guard dx > NowPlayingPresentationMetrics.edgeSwipeDistance,
                      abs(dx) > abs(dy) * 1.4 else { return }
                dismiss()
            }
    }

    private var dismissGesture: some Gesture {
        // The surface itself moves during the drag. Measuring in global
        // coordinates keeps the gesture origin fixed and prevents feedback
        // oscillation between the finger and the moving hit target.
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                dragState.update(value.translation.height)
            }
            .onEnded { value in
                dragState.finish(
                    value.translation.height,
                    value.predictedEndTranslation.height
                )
            }
    }

    private func dismiss() {
        AppTouchFeedback.perform()
        if let dismissAnimation {
            withAnimation(dismissAnimation) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }
}

@MainActor
private final class NowPlayingDragState: ObservableObject {
    @Published var offset: CGFloat = 0
    var usesCustomDrag = false
    var onDismiss: (() -> Void)?

    lazy var dismissAction: () -> Void = { [weak self] in
        self?.onDismiss?()
    }

    lazy var dragAction: NowPlayingDismissDragAction = NowPlayingDismissDragAction(
        onChanged: { [weak self] translation in
            guard let self, self.usesCustomDrag else { return }
            self.update(translation)
        },
        onEnded: { [weak self] translation, predicted in
            self?.finish(translation, predicted)
        }
    )

    func update(_ translation: CGFloat) {
        let clamped = max(translation, 0)
        guard clamped != offset else { return }
        offset = clamped
    }

    func finish(_ translation: CGFloat, _ predictedTranslation: CGFloat) {
        // 系统转场模式下不抢 dismiss，避免与系统 interactive
        // dismissal 双轨导致横屏退出突兀（竖屏一直走系统路径）。
        guard usesCustomDrag else { return }
        if NowPlayingPresentationMetrics.shouldDismiss(
            translation: translation,
            predictedTranslation: predictedTranslation
        ) {
            onDismiss?()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                offset = 0
            }
        }
    }
}

private struct NowPlayingDragEffect: ViewModifier {
    @ObservedObject var dragState: NowPlayingDragState
    let landscape: Bool
    let usesCustomDrag: Bool
    let maxCornerRadius: CGFloat

    func body(content: Content) -> some View {
        let offset = (usesCustomDrag || landscape) ? dragState.offset : 0
        if landscape {
            // radius = min(maxCornerRadius, offset) <= offset，底边已下移出屏幕至少 offset，
            // 故仅顶部两角在屏内平滑变圆；静止态 radius == 0 保持完整直角。
            // 使用 RoundedRectangle 的 .clipShape 直接走 CALayer.cornerRadius 硬件裁切，
            // 无需 .mask 的全屏离屏合成。
            let radius = min(maxCornerRadius, max(0, offset))
            content
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .offset(y: offset)
        } else {
            content
                .offset(y: offset)
        }
    }
}
#endif
