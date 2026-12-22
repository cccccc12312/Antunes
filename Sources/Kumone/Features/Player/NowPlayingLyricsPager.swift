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
/// The iPhone now-playing lyrics container: supports right-swipe dismissal
/// while suppressing accidental lyric line seeks/taps triggered by horizontal drags.
struct NowPlayingLyricsPager<Lyrics: View>: View {
    let isShown: Bool
    let horizontalInset: CGFloat
    @Binding var suppressLyricsTapUntil: Date
    private let lyrics: Lyrics

    @Environment(\.dismissNowPlayingAction) private var dismissNowPlaying
    @State private var isHorizontalDrag = false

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
    }

    private var horizontalSwipe: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if !isHorizontalDrag {
                    guard abs(dx) > 10, abs(dx) > abs(dy) * 1.2 else { return }
                    isHorizontalDrag = true
                }
                suppressLyricsTapUntil = Date().addingTimeInterval(0.4)
            }
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                let wasHorizontal = isHorizontalDrag || (abs(dx) > 10 && abs(dx) > abs(dy) * 1.2)
                isHorizontalDrag = false
                guard wasHorizontal else { return }
                suppressLyricsTapUntil = Date().addingTimeInterval(0.4)
                if dx >= 56, abs(dx) > abs(dy) * 1.4, let dismissNowPlaying {
                    dismissNowPlaying()
                }
            }
    }
}
#endif
