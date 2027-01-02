import SwiftUI

/// "查看评论" in a song's menus. Cloud uploads have no public thread.
struct SongCommentsMenuButton: View {
    let track: Track
    var showsIcons = false
    let action: () -> Void

    static func isAvailable(for track: Track) -> Bool { track.id > 0 && !track.isCloud }

    var body: some View {
        if Self.isAvailable(for: track) {
            Button(action: action) {
                if showsIcons {
                    Label("查看评论", systemImage: "text.bubble")
                } else {
                    Text("查看评论")
                }
            }
        }
    }
}

/// A song's hot and latest comments, presented as a sheet on both platforms.
struct SongCommentsView: View {
    let track: Track

    @StateObject private var content: SongCommentsContent
    @ObservedObject private var toasts = ToastCenter.shared
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var detent: PresentationDetent = .medium
    #endif

    init(track: Track) {
        self.track = track
        _content = StateObject(wrappedValue: SongCommentsContent(track: track))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            phaseContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 520, maxWidth: 760, minHeight: 420, idealHeight: 640, maxHeight: 960)
        #else
        .modifier(CommentsSheetInteraction(detent: $detent))
        .modifier(ReadableGlassSheet())
        .presentationDragIndicator(.visible)
        #endif
        // A sheet covers the window's own toast overlay (#182); errors from a
        // like must still be seen here.
        .overlay(alignment: .top) {
            if showsToastHere, let toast = toasts.current {
                ToastView(toast: toast)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.3), value: toasts.current)
        .accessibilityIdentifier("songCommentsSheet")
        .task {
            if content.phase == .idle { await content.loadFirstPage() }
        }
    }

    /// On a medium-height iPhone sheet the window's toast is still in view above it.
    private var showsToastHere: Bool {
        #if os(iOS)
        return detent == .large
        #else
        return true
        #endif
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .appMaterial(.quaternary.opacity(0.6), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("关闭")
        }
        .padding(16)
    }

    private var subtitle: String {
        var parts: [String] = []
        if !track.artistNames.isEmpty { parts.append(track.artistNames) }
        if content.phase == .loaded, content.total > 0 {
            parts.append(String(localized: "\(content.total) 条评论", bundle: AppLanguage.bundle))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: States

    private var phaseContent: some View {
        SongCommentsList(track: track, content: content)
    }
}

#if os(iOS)
private struct CommentsSheetInteraction: ViewModifier {
    @Binding var detent: PresentationDetent

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content
                .presentationDetents([.medium, .large], selection: $detent)
                .presentationContentInteraction(.scrolls)
        } else {
            content.presentationDetents([.medium], selection: $detent)
        }
    }
}
#endif

/// One song's comments with their loading, error and empty states: hot ones,
/// then the latest a page at a time. Shared by the comments sheet and the
/// iPhone now-playing page.
struct SongCommentsList: View {
    private enum CommentTab: Hashable {
        case hot
        case latest
    }

    let track: Track
    @ObservedObject var content: SongCommentsContent
    /// Presents the share sheet for a comment. Without one the list presents
    /// it itself; the now-playing page passes its own, since a sheet raised
    /// from inside its pager closes again when the pages refresh.
    var onShare: ((SongComment) -> Void)? = nil
    @EnvironmentObject private var account: AccountStore
    @State private var sharedComment: SongComment?
    @State private var menuComment: SongComment?
    #if os(iOS)
    @AppStorage("customGlass") private var usesGlassMenu = false
    #else
    private let usesGlassMenu = false
    #endif
    @State private var selectedTab: CommentTab = .hot

    private var canLike: Bool { content.selectedPlatform == .netease && account.authenticatedAccountID != nil }
    private var showsTabs: Bool { !content.latest.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            platformBar
            phaseContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(iOS)
        // Present inside the comments panel so UIKit never moves the parent sheet.
        .accessibilityHidden(menuComment != nil)
        .overlay(alignment: .bottom) {
            if let comment = menuComment {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { menuComment = nil }
                    .accessibilityHidden(true)
                VStack(spacing: 2) {
                    HStack {
                        Text("评论操作").font(.headline)
                        Spacer()
                        Button { menuComment = nil } label: {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("关闭")
                    }
                    Divider()
                    CommentActions(comment: comment) { share(comment) }
                        .buttonStyle(GlassMenuButtonStyle { action in
                            menuComment = nil
                            AppTouchFeedback.perform()
                            action()
                        })
                }
                .buttonStyle(.plain)
                .padding(12)
                .background { AnyuGlassSurface(shape: RoundedRectangle(cornerRadius: 28), minimumStrength: 0.82) }
                .padding(8)
                .accessibilityAction(.escape) { menuComment = nil }
            }
        }
        .onChange(of: track.id) { _ in menuComment = nil }
        #endif
        .sheet(item: $sharedComment) { comment in
            CommentShareSheet(track: track, comment: comment)
        }
        .onChange(of: content.selectedPlatform) { _ in
            menuComment = nil
            selectedTab = .hot
        }
        .onChange(of: content.phase) { phase in
            if phase == .loaded, content.hot.isEmpty, !content.latest.isEmpty {
                selectedTab = .latest
            }
        }
        .onAppear {
            if content.phase == .loaded, content.hot.isEmpty, !content.latest.isEmpty {
                selectedTab = .latest
            }
        }
    }

    private var platformBar: some View {
        HStack(spacing: 6) {
            ForEach(MusicPlatform.allCases) { item in
                let selected = content.selectedPlatform == item
                Button {
                    Task { await content.selectPlatform(item) }
                } label: {
                    Text(item.shortBadge)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .foregroundStyle(selected ? .white : .secondary)
                        .background(
                            Capsule()
                                .fill(selected ? Theme.brandCardColors(item)[1] : Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch content.phase {
        case .idle, .loading:
            ProgressView()
                .controlSize(.small)
                .tint(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ErrorStateView(message: message) {
                Task { await content.retry() }
            }
        case .loaded:
            if content.isEmpty {
                EmptyStateView(icon: "text.bubble", title: LocalizedStringKey(content.unmatchedPlatformMessage ?? "还没有评论"))
            } else {
                commentList
            }
        }
    }

    private var commentList: some View {
        VStack(spacing: 0) {
            if showsTabs {
                Picker("评论排序", selection: $selectedTab) {
                    Text("热门评论").tag(CommentTab.hot)
                    Text("最新评论").tag(CommentTab.latest)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 6)
            }

            if showsTabs, selectedTab == .hot, content.hot.isEmpty {
                EmptyStateView(icon: "text.bubble", title: "暂无热门评论")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !showsTabs || selectedTab == .hot {
                            if !showsTabs { sectionTitle("热门评论") }
                            let hotTriggerIndex = max(0, content.hot.count - 3)
                            ForEach(Array(content.hot.enumerated()), id: \.element.id) { idx, comment in
                                row(comment)
                                    .onAppear {
                                        if idx >= hotTriggerIndex {
                                            Task { await content.loadMoreHot() }
                                        }
                                    }
                            }
                            hotFooter
                        } else {
                            let latestTriggerIndex = max(0, content.latest.count - 3)
                            ForEach(Array(content.latest.enumerated()), id: \.element.id) { idx, comment in
                                row(comment)
                                    .onAppear {
                                        if idx >= latestTriggerIndex {
                                            Task { await content.loadMore() }
                                        }
                                    }
                            }
                            footer
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .id(selectedTab)
            }
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 14)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ comment: SongComment) -> some View {
        SongCommentRow(
            comment: comment,
            canLike: canLike,
            isPending: content.pendingLikes.contains(comment.id),
            onLike: { toggleLike(comment) },
            onShare: { share(comment) },
            openMenu: usesGlassMenu ? { menuComment = comment } : nil
        )
    }

    @ViewBuilder
    private var hotFooter: some View {
        Group {
            if content.isLoadingMoreHot {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            } else if let error = content.loadMoreHotError {
                VStack(spacing: 6) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await content.loadMoreHot() }
                    }
                    .controlSize(.small)
                }
            } else if !content.hasMoreHot, !content.hot.isEmpty {
                Text("没有更多评论了")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var footer: some View {
        Group {
            if content.isLoadingMore {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            } else if let error = content.loadMoreError {
                VStack(spacing: 6) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await content.retry() }
                    }
                    .controlSize(.small)
                }
            } else if !content.hasMore, !content.latest.isEmpty {
                Text("没有更多评论了")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    private func share(_ comment: SongComment) {
        if let onShare {
            onShare(comment)
        } else {
            sharedComment = comment
        }
    }

    private func toggleLike(_ comment: SongComment) {
        guard content.selectedPlatform == .netease else {
            ToastCenter.shared.show(String(localized: "当前仅支持在网易云评论区点赞", bundle: AppLanguage.bundle))
            return
        }
        guard account.authenticatedAccountID != nil else {
            ToastCenter.shared.show(String(localized: "登录后可点赞评论", bundle: AppLanguage.bundle))
            return
        }
        Task {
            do {
                try await content.toggleLike(commentID: comment.id)
            } catch is CancellationError {
                return
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }
}

private struct CommentActions: View {
    let comment: SongComment
    let onShare: () -> Void

    var body: some View {
        Group {
            Button(action: onShare) {
                Label("分享评论", systemImage: "square.and.arrow.up")
            }
            Button {
                Platform.copyToPasteboard(string: comment.content)
                ToastCenter.shared.show(String(localized: "评论已复制", bundle: AppLanguage.bundle))
            } label: {
                Label("复制评论", systemImage: "doc.on.doc")
            }
        }
    }
}

private struct CommentMenu: ViewModifier {
    let comment: SongComment
    let onShare: () -> Void
    let openMenu: (() -> Void)?

    func body(content: Content) -> some View {
        if let openMenu {
            content
                .onLongPressGesture {
                    AppTouchFeedback.perform()
                    openMenu()
                }
                .accessibilityAction(named: Text("更多操作"), openMenu)
        } else {
            content.contextMenu { CommentActions(comment: comment, onShare: onShare) }
        }
    }
}

private struct SongCommentRow: View {
    let comment: SongComment
    let canLike: Bool
    let isPending: Bool
    let onLike: () -> Void
    let onShare: () -> Void
    let openMenu: (() -> Void)?

    #if os(macOS)
    private static let nameFont = Font.system(size: 12.5, weight: .medium)
    private static let metaFont = Font.system(size: 11)
    private static let bodyFont = Font.system(size: 13.5)
    private static let replyFont = Font.system(size: 12.5)
    private static let avatarSize: CGFloat = 34
    #else
    private static let nameFont = Font.footnote.weight(.medium)
    private static let metaFont = Font.caption2
    private static let bodyFont = Font.subheadline
    private static let replyFont = Font.footnote
    private static let avatarSize: CGFloat = 36
    #endif

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            CachedAsyncImage(url: comment.avatarURL?.resizedImageURL(96), animated: false) {
                ZStack {
                    Circle().fill(.quaternary.opacity(0.5))
                    Image(systemName: "person.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: Self.avatarSize, height: Self.avatarSize)
            .clipShape(Circle())
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(comment.nickname.isEmpty ? String(localized: "匿名用户", bundle: AppLanguage.bundle) : comment.nickname)
                            .font(Self.nameFont)
                            .lineLimit(1)
                        if !metadata.isEmpty {
                            Text(metadata)
                                .font(Self.metaFont)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    likeButton
                }

                Text(comment.content)
                    .font(Self.bodyFont)
                    .foregroundStyle(.primary)
                    .textSelectionOnMac()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let reply = comment.reply {
                    Text(replyText(reply))
                        .font(Self.replyFont)
                        .foregroundStyle(.secondary)
                        .textSelectionOnMac()
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.quaternary.opacity(0.45),
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
                }
            }
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Divider()
                .opacity(0.5)
                .padding(.leading, Self.avatarSize + 10)
        }
        .contentShape(Rectangle())
        .modifier(CommentMenu(comment: comment, onShare: onShare, openMenu: openMenu))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("songCommentRow")
        .accessibilityAction(named: Text("分享评论"), onShare)
    }

    private var metadata: String {
        var parts: [String] = []
        if let time = comment.time {
            parts.append(time.formatted(.relative(presentation: .named)))
        }
        if let location = comment.ipLocation {
            parts.append(String(localized: "来自 \(location)", bundle: AppLanguage.bundle))
        }
        return parts.joined(separator: " · ")
    }

    private func replyText(_ reply: SongComment.Reply) -> String {
        if let content = reply.content {
            return String(localized: "回复 @\(reply.nickname)：\(content)", bundle: AppLanguage.bundle)
        }
        return String(localized: "回复 @\(reply.nickname)", bundle: AppLanguage.bundle)
    }

    private var likeButton: some View {
        Button(action: onLike) {
            HStack(spacing: 3) {
                Image(systemName: comment.liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                if comment.likedCount > 0 {
                    Text(Formatters.playCount(comment.likedCount))
                        .monospacedDigit()
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(comment.liked ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            .padding(.vertical, 4)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .disabled(!canLike || isPending)
        .opacity(canLike ? 1 : 0.7)
        .accessibilityLabel(comment.liked ? "取消点赞" : "点赞")
        .accessibilityValue(Text(verbatim: String(comment.likedCount)))
        .accessibilityIdentifier("songCommentLikeButton")
    }
}

private extension View {
    /// Selectable text on macOS. On iOS a long press on selectable text
    /// opens the text's own menu, which would hide the row's share and copy
    /// menu; 复制评论 there copies the comment instead.
    @ViewBuilder
    func textSelectionOnMac() -> some View {
        #if os(macOS)
        textSelection(.enabled)
        #else
        self
        #endif
    }
}
