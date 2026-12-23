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

extension EnvironmentValues {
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
    @State private var dragOffset: CGFloat = 0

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
            let usesCustomDrag = isInteractive && (landscape || !usesSystemInteractiveDismissal)

            ZStack(alignment: .top) {
                content
                    .environment(\.dismissNowPlayingAction, dismiss)
                    .environment(
                        \.dismissNowPlayingDragAction,
                        dismissDragAction(usesCustomDrag: usesCustomDrag)
                    )

                if isInteractive {
                    // 压在内容之上：歌词页的横向分页手势在下面，右滑才能稳定退出。
                    edgeSwipeBack.allowsHitTesting(true)
                    if !landscape { dragIndicator(landscape: false) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .interactiveDismissDisabled(landscape && usesSystemInteractiveDismissal)
            .onChange(of: landscape) { _ in dragOffset = 0 }
            // 横屏歌词保持整屏高度。把手单独覆盖在最上层，不参与双栏布局。
            .overlay(alignment: .top) {
                if landscape {
                    dragIndicatorSurface(landscape: true)
                        .allowsHitTesting(false)
                        .accessibilityLabel("下拉关闭播放页")
                        .accessibilityAction(named: Text("关闭播放页"), dismiss)
                }
            }
            // 先按完整屏幕裁切，再整体下移，避免裁到安全区内侧或随下拉距离改变边界。
            .mask {
                if landscape {
                    landscapeTopMask(proxy)
                } else {
                    Rectangle().ignoresSafeArea()
                }
            }
            .offset(y: usesCustomDrag ? dragOffset : 0)
        }
    }

    private func landscapeTopDismissGesture(enabled: Bool, usesCustomDrag: Bool) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .onChanged { value in
                guard enabled, usesCustomDrag, isPresented,
                      value.startLocation.y <= NowPlayingPresentationMetrics.landscapeIndicatorHitHeight else { return }
                let dy = value.translation.height
                guard dy > abs(value.translation.width) * 1.1 else { return }
                updateDismissDrag(dy)
            }
            .onEnded { value in
                guard enabled, isPresented,
                      value.startLocation.y <= NowPlayingPresentationMetrics.landscapeIndicatorHitHeight else { return }
                let dy = value.translation.height
                guard dy > max(10, abs(value.translation.width) * 1.2) else {
                    if usesCustomDrag { updateDismissDrag(0) }
                    return
                }
                finishDismissDrag(dy, value.predictedEndTranslation.height)
            }
    }

    @ViewBuilder
    private func landscapeTopMask(_ proxy: GeometryProxy) -> some View {
        let insets = proxy.safeAreaInsets
        let height = proxy.size.height + insets.top + insets.bottom
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let estimate = phone ? min(62, height * 0.14) : 18
        // 旧系统没有公开的屏幕半径。下拉时逐步露出圆角，归位时不裁掉直屏机型的内容。
        let radius = min(estimate, max(0, dragOffset))
        Group {
            if #available(iOS 26.0, *) {
                ConcentricRectangle(uniformTopCorners: .concentric(minimum: .fixed(radius)),
                                    uniformBottomCorners: .fixed(0))
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .padding(.bottom, -estimate)
            }
        }
        .padding(EdgeInsets(top: -insets.top, leading: -insets.leading,
                            bottom: -insets.bottom, trailing: -insets.trailing))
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
                updateDismissDrag(value.translation.height)
            }
            .onEnded { value in
                finishDismissDrag(
                    value.translation.height,
                    value.predictedEndTranslation.height
                )
            }
    }

    private func dismissDragAction(usesCustomDrag: Bool) -> NowPlayingDismissDragAction {
        NowPlayingDismissDragAction(
            onChanged: { translation in
                guard usesCustomDrag else { return }
                updateDismissDrag(translation)
            },
            onEnded: finishDismissDrag
        )
    }

    private func updateDismissDrag(_ translation: CGFloat) {
        dragOffset = max(translation, 0)
    }

    private func finishDismissDrag(_ translation: CGFloat, _ predictedTranslation: CGFloat) {
        if NowPlayingPresentationMetrics.shouldDismiss(
            translation: translation,
            predictedTranslation: predictedTranslation
        ) {
            dismiss()
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
                dragOffset = 0
            }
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
#endif
