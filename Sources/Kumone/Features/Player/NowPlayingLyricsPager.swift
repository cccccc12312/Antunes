import SwiftUI

private struct LyricsTapSuppressionKey: EnvironmentKey {
    static let defaultValue: () -> Bool = { false }
}

extension EnvironmentValues {
    var isLyricsTapSuppressed: () -> Bool {
        get { self[LyricsTapSuppressionKey.self] }
        set { self[LyricsTapSuppressionKey.self] = newValue }
    }
}

#if os(iOS)
/// Tracks a right-swipe exit drag. Once locked horizontally, the player follows
/// both horizontal (clamped ≥ 0) and vertical finger movement so it feels as
/// fluid as pull-down dismissal. GestureState resets it on cancel/end.
struct PlayerRightDragState: Equatable {
    var locked = false
    var offset: CGSize = .zero

    mutating func update(translation: CGSize) {
        if !locked {
            guard translation.width > abs(translation.height) * 1.2 else {
                offset = .zero
                return
            }
            locked = true
        }
        offset = CGSize(width: max(0, translation.width), height: translation.height)
    }
}

/// GestureState 在系统取消手势时也会归零，避免播放器卡在半途。
struct PlayerRightDragKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero && (value == .zero || hypot(next.width, next.height) > hypot(value.width, value.height)) {
            value = next
        }
    }
}

/// The iPhone now-playing lyrics container: supports right-swipe dismissal
/// while suppressing accidental lyric line seeks/taps triggered by horizontal drags.
struct NowPlayingLyricsPager<Lyrics: View>: View {
    let isShown: Bool
    let horizontalInset: CGFloat
    @Binding var suppressLyricsTapUntil: Date
    private let lyrics: Lyrics

    @Environment(\.dismissNowPlayingAction) private var dismissNowPlaying
    @GestureState private var isHorizontalDrag = false
    @GestureState private var rightDragState = PlayerRightDragState()
    @State private var rightDragLocked = false

    init(
        isShown: Bool,
        horizontalInset: CGFloat,
        suppressLyricsTapUntil: Binding<Date> = .constant(.distantPast),
        @ViewBuilder lyrics: () -> Lyrics
    ) {
        self.isShown = isShown
        self.horizontalInset = horizontalInset
        self._suppressLyricsTapUntil = suppressLyricsTapUntil
        self.lyrics = lyrics()
    }

    var body: some View {
        lyrics
            .environment(\.isLyricsTapSuppressed, { Date() < suppressLyricsTapUntil })
            .simultaneousGesture(horizontalSwipe)
            .preference(key: PlayerRightDragKey.self, value: rightDragState.offset)
    }

    private var horizontalSwipe: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($isHorizontalDrag) { value, horizontal, _ in
                if abs(value.translation.width) > abs(value.translation.height) * 1.2 {
                    horizontal = true
                }
            }
            .updating($rightDragState) { value, state, _ in
                guard isShown, dismissNowPlaying != nil else { return }
                state.update(translation: value.translation)
            }
            .onChanged { value in
                if isShown, dismissNowPlaying != nil {
                    rightDragLocked = rightDragState.locked
                }
                guard isHorizontalDrag || rightDragLocked || abs(value.translation.width) > abs(value.translation.height) * 1.2 else { return }
                suppressLyricsTapUntil = Date().addingTimeInterval(0.4)
            }
            .onEnded { value in
                let wasLocked = rightDragLocked
                rightDragLocked = false
                let dx = value.translation.width
                let dy = value.translation.height
                let wasHorizontal = wasLocked || isHorizontalDrag || (abs(dx) > 10 && abs(dx) > abs(dy) * 1.2)
                guard wasHorizontal else { return }
                suppressLyricsTapUntil = Date().addingTimeInterval(0.4)
                guard let dismissNowPlaying else { return }
                if wasLocked {
                    if dx >= 56 || NowPlayingPresentationMetrics.shouldDismiss(
                        translation: dy,
                        predictedTranslation: value.predictedEndTranslation.height
                    ) {
                        dismissNowPlaying()
                    }
                } else if dx >= 56, abs(dx) > abs(dy) * 1.4 {
                    dismissNowPlaying()
                }
            }
    }
}
#endif
