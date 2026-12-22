import SwiftUI

#if os(iOS)

extension EnvironmentValues {
    @Entry var usesSafariBottomBar = false
}

struct CollectionCoverPreference: DynamicProperty {
    @AppStorage("collectionCoverStyle") private var portrait = "gradient"
    @AppStorage("collectionCoverStyleLandscape") private var landscape = "gradientFlow"

    var portraitSelection: Binding<String> {
        Binding(get: { style(landscape: false) }, set: { value in
            // Freeze the old shared choice before the first portrait edit.
            if landscape.isEmpty { landscape = portrait }
            portrait = value
        })
    }

    var landscapeSelection: Binding<String> {
        Binding(get: { style(landscape: true) }, set: { landscape = $0 })
    }

    func style(landscape: Bool) -> String {
        if landscape { return self.landscape.isEmpty ? portrait : self.landscape }
        // 横屏专用的封面排列（流光、Cover Flow）不进竖屏，竖屏回落到柔和。
        if portrait == CollectionGradientStyle.flow.rawValue
            || portrait == CollectionGradientStyle.coverFlow.rawValue {
            return CollectionGradientStyle.soft.rawValue
        }
        return portrait
    }
}

struct CoverFlowSurfacePreference: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Shared composition for playlist and album detail pages.
struct GradientCollectionPage<Tools: View, Rows: View>: View {
    let width: CGFloat
    let rowsProvideClearance: Bool
    let landscapeLeftWidth: CGFloat?
    let coverURL: URL?
    let style: CollectionGradientStyle
    var portraitSquareCover = false
    /// 横屏 Cover Flow 的封面来源；空歌单保留导航标题和状态提示。
    var coverFlowItems: [CoverFlowStripItem] = []
    var coverFlowFocus: (Int) -> Void = { _ in }
    var coverFlowOpen: (Int) -> Void = { _ in }
    /// 横屏三种渐变封面也要能定位当前歌曲：滚到列表里正在唱的那一行。
    var locateCurrent: (() -> Void)? = nil
    /// 当前歌曲是否在本页列表里；不在时导航栏那颗定位键隐藏。
    var canLocateCurrent = false
    let title: String
    let author: String?
    var authorLink: Destination? = nil
    let description: String?
    var editDescription: (() -> Void)? = nil
    var isFavorite = false
    var canPlay = true
    let play: () -> Void
    var favorite: (() -> Void)? = nil
    let shuffle: () -> Void
    var searchLabel: LocalizedStringKey = "在歌单内查找"
    var search: (() -> Void)? = nil
    @ViewBuilder var tools: () -> Tools
    @ViewBuilder var rows: () -> Rows

    /// 横屏 Cover Flow 的「定位当前歌曲」：写入当前曲目 id，整排封面滚到它。
    @AppStorage("customGlass") private var customGlass = false
    @State private var coverFlowFocusRequest: String?
    @State private var coverFlowFocusNonce = 0
    @EnvironmentObject private var player: PlayerService
    @State private var image: PlatformImage?
    @State private var palette: ArtworkColors
    @State private var hasPalette: Bool
    @State private var flowCoverAspect = 0
    @State private var showDescription = false
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 迷你播放条矩形（屏幕坐标）：封面正方形取底边，文字块停在它上沿。
    @Environment(\.miniPlayerFrame) private var miniPlayerFrame
    @Environment(\.usesSafariBottomBar) private var usesSafariBottomBar

    @MainActor
    init(
        width: CGFloat,
        rowsProvideClearance: Bool = false,
        landscapeLeftWidth: CGFloat?,
        coverURL: URL?,
        style: CollectionGradientStyle,
        portraitSquareCover: Bool = false,
        coverFlowItems: [CoverFlowStripItem] = [],
        coverFlowFocus: @escaping (Int) -> Void = { _ in },
        coverFlowOpen: @escaping (Int) -> Void = { _ in },
        locateCurrent: (() -> Void)? = nil,
        canLocateCurrent: Bool = false,
        title: String,
        author: String?,
        authorLink: Destination? = nil,
        description: String?,
        editDescription: (() -> Void)? = nil,
        isFavorite: Bool = false,
        canPlay: Bool = true,
        play: @escaping () -> Void,
        favorite: (() -> Void)? = nil,
        shuffle: @escaping () -> Void,
        searchLabel: LocalizedStringKey = "在歌单内查找",
        search: (() -> Void)? = nil,
        @ViewBuilder tools: @escaping () -> Tools,
        @ViewBuilder rows: @escaping () -> Rows
    ) {
        self.rowsProvideClearance = rowsProvideClearance
        self.width = width
        self.landscapeLeftWidth = landscapeLeftWidth
        self.coverURL = coverURL
        self.style = style
        self.portraitSquareCover = portraitSquareCover
        self.coverFlowItems = coverFlowItems
        self.coverFlowFocus = coverFlowFocus
        self.coverFlowOpen = coverFlowOpen
        self.locateCurrent = locateCurrent
        self.canLocateCurrent = canLocateCurrent
        self.title = title
        self.author = author
        self.authorLink = authorLink
        self.description = description
        self.editDescription = editDescription
        self.isFavorite = isFavorite
        self.canPlay = canPlay
        self.play = play
        self.favorite = favorite
        self.shuffle = shuffle
        self.searchLabel = searchLabel
        self.search = search
        self.tools = tools
        self.rows = rows

        let initialAspect: Int
        if landscapeLeftWidth != nil {
            initialAspect = style == .flow && !portraitSquareCover ? 0 : 100
        } else if portraitSquareCover {
            initialAspect = 100
        } else {
            let coverHeight = min(max(260, width), 520)
            initialAspect = max(1, Int((width / coverHeight * 100).rounded()))
        }

        var resolvedImage: PlatformImage? = nil
        var resolvedPalette: ArtworkColors = .collectionFallback
        var resolved = false
        if let coverURL {
            if let mem = ImageCache.shared.memoryImage(for: coverURL) {
                resolvedImage = mem
            } else if coverURL.isFileURL, let data = try? Data(contentsOf: coverURL), let img = PlatformImage(data: data) {
                resolvedImage = img
            }
            if initialAspect > 0 {
                if let cached = ArtworkPalette.cachedCollection(cacheKey: coverURL.absoluteString, aspect: initialAspect, style: style) {
                    resolvedPalette = cached
                    resolved = true
                } else if let img = resolvedImage {
                    resolvedPalette = ArtworkPalette.collection(from: img, cacheKey: coverURL.absoluteString, aspect: initialAspect, style: style)
                    resolved = true
                }
            }
        }
        _image = State(initialValue: resolvedImage)
        _palette = State(initialValue: resolvedPalette)
        _hasPalette = State(initialValue: resolved)
    }

    /// 正在播放的曲目在这排封面里的位置；不在本歌单里时为 nil（定位键隐藏）。
    private var coverFlowCurrentIndex: Int? {
        guard let id = player.currentTrack?.id else { return nil }
        let key = String(id)
        return coverFlowItems.firstIndex { $0.id == key }
    }

    private var heroAccent: Color { portraitSquareCover ? (palette.heroAccent ?? palette.secondary) : palette.secondary }
    private var coverHeight: CGFloat { min(max(260, width), 520) }
    private var hasFlow: Bool { style == .flow && palette.flowEdges.count == 4 }
    private var coverAspect: Int {
        if landscapeLeftWidth != nil { return style == .flow && !portraitSquareCover ? flowCoverAspect : 100 }
        if portraitSquareCover { return 100 }
        return max(1, Int((width / coverHeight * 100).rounded()))
    }

    private var showsCoverFlow: Bool {
        landscapeLeftWidth != nil && style == .coverFlow && portraitSquareCover
    }

    private var artworkColorScheme: ColorScheme? {
        showsCoverFlow || !hasPalette ? nil : (palette.isLight ? .light : .dark)
    }

    private var surface: Color {
        showsCoverFlow ? (systemColorScheme == .dark ? Color.black : Color.white)
            : (hasPalette ? palette.primary : Platform.windowBackgroundColor)
    }

    var body: some View {
        Group {
            if showsCoverFlow && coverFlowItems.isEmpty {
                ScrollView {
                    collectionSongs
                    PlayerClearanceSpacer()
                }
            } else if showsCoverFlow {
                // 整页就是那一排封面：列表与文字块都收起，只剩 Cover Flow。
                // 下方给播放控制器留出的高度通过 bottomInset 交给几何计算，
                // 这样封面、反光和标题不会被底栏压住。
                GeometryReader { proxy in
                    PlaylistCoverFlow(items: coverFlowItems,
                                      initialID: coverFlowItems.first?.id,
                                      // Safari 的安全区已包括播放条和板块栏，只有自绘底栏需要额外让位。
                                      bottomInset: proxy.safeAreaInsets.bottom + (usesSafariBottomBar ? 0 : 92),
                                      topInset: usesSafariBottomBar ? max(64, proxy.safeAreaInsets.top) : 64,
                                      fitsSafariBars: usesSafariBottomBar,
                                      focusID: coverFlowFocusRequest,
                                      focusNonce: coverFlowFocusNonce,
                                      onFocus: { id in
                                          if let index = coverFlowItems.firstIndex(where: { $0.id == id }) {
                                              coverFlowFocus(index)
                                          }
                                      },
                                      onOpen: { item in
                                          if let index = coverFlowItems.firstIndex(where: { $0.id == item.id }) {
                                              coverFlowOpen(index)
                                          }
                                      })
                    .ignoresSafeArea()
                }
            } else if let fallbackLeftWidth = landscapeLeftWidth {
                GeometryReader { proxy in
                    // 歌单封面从屏幕顶延伸到播放控制器底边，保持正方形。
                    let side = landscapeSide(available: proxy.size.width,
                                             topInset: proxy.safeAreaInsets.top,
                                             fallback: fallbackLeftWidth)
                    let contentLeft = proxy.frame(in: .global).minX
                    let flowOffset = portraitSquareCover && hasFlow ? max(0, (miniPlayerFrame?.minX ?? contentLeft) - contentLeft) : 0
                    let copyWidth = landscapeCopyWidth(available: proxy.size.width,
                                                       fallback: fallbackLeftWidth)
                    // 文字宽度保持不变，中心与实际封面一致（流光封面可能向右偏移）。
                    let copyOffset = portraitSquareCover ? (side - copyWidth) / 2 + flowOffset : 0
                    HStack(alignment: .top, spacing: 0) {
                        landscapeHero(copyWidth: copyWidth).frame(width: side)
                            .offset(x: copyOffset)
                        ScrollView {
                            collectionSongs
                            PlayerClearanceSpacer()
                        }
                        .scrollIndicators(.hidden)
                    }
                    .background {
                        GeometryReader { viewport in
                            let viewportLeft = viewport.frame(in: .global).minX
                            let left = max(0, contentLeft - viewportLeft)
                            let flowLeft = left + flowOffset
                            let inset = min(12, viewport.size.height * 0.03)
                            let cover = portraitSquareCover
                                ? CGRect(x: flowLeft, y: 0, width: side, height: side)
                                : CGRect(x: left, y: 0, width: side, height: viewport.size.height).insetBy(dx: inset, dy: inset)
                            ZStack(alignment: .topLeading) {
                                if hasFlow {
                                    CollectionFlowBackdrop(edges: palette.flowEdges, isLight: palette.isLight, cover: cover)
                                    flowLandscapeArtwork(size: cover.size).offset(x: cover.minX, y: cover.minY)
                                } else {
                                    landscapeArtwork(side: side).offset(x: left)
                                }
                            }
                            .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
                            .onGeometryChange(for: Int.self) { _ in
                                guard cover.height > 0, cover.width > 0 else { return 0 }
                                return max(1, Int((cover.width / cover.height * 100).rounded()))
                            } action: { flowCoverAspect = $0 }
                        }
                        .ignoresSafeArea(.container)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
            } else {
                ScrollView {
                    if portraitSquareCover {
                        squarePlaylistHero
                    } else {
                        hero
                    }
                    collectionSongs
                    if !rowsProvideClearance { PlayerClearanceSpacer() }
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .background(surface.ignoresSafeArea())
        .environment(\.colorScheme, artworkColorScheme ?? systemColorScheme)
        .preference(key: CoverFlowSurfacePreference.self, value: showsCoverFlow)
        .toolbarBackground(.hidden, for: .navigationBar)
        .modifier(CollectionNavigationBarScheme(scheme: artworkColorScheme))
        .compatSymmetricTopEdgeEffect()
        .toolbar {
            if showsCoverFlow {
                ToolbarItem(placement: .principal) {
                    Text(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "歌单") : title)
                        .font(.headline)
                        .foregroundStyle(systemColorScheme == .dark ? Color.white : Color.black)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            if landscapeLeftWidth != nil {
                if #available(iOS 26.0, *), customGlass {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 16) { landscapeActions }
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background { AnyuGlassSurface(shape: Capsule()) }
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItemGroup(placement: .topBarTrailing) { landscapeActions }
                }
            }
        }
        .task(id: "\(coverURL?.absoluteString ?? "")|\(coverAspect)|\(style.rawValue)") {
            guard let coverURL else {
                image = nil
                palette = .collectionFallback
                hasPalette = false
                return
            }
            let aspect = coverAspect
            guard aspect > 0 else { return }
            let decoded: PlatformImage?
            if let mem = ImageCache.shared.memoryImage(for: coverURL) {
                decoded = mem
            } else if coverURL.isFileURL, let data = try? Data(contentsOf: coverURL), let local = PlatformImage(data: data) {
                decoded = local
            } else {
                decoded = await ImageCache.shared.image(for: coverURL)
            }
            guard !Task.isCancelled else { return }
            let nextPalette = decoded.map { ArtworkPalette.collection(from: $0, cacheKey: coverURL.absoluteString, aspect: aspect, style: style) }
                ?? .collectionFallback
            if hasPalette && palette == nextPalette && image != nil {
                if image !== decoded { image = decoded }
                return
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                image = decoded
                palette = nextPalette
                hasPalette = decoded != nil
            }
        }
        .sheet(isPresented: $showDescription) {
            NavigationStack {
                ScrollView { Text(description ?? "").padding(20).frame(maxWidth: .infinity, alignment: .leading) }
                    .navigationTitle("简介")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showDescription = false } } }
            }
        }
    }

    private var collectionSongs: some View {
        VStack(spacing: 0) {
            tools().padding(.horizontal, 16)
            rows()
        }
    }

    private func landscapeHero(copyWidth: CGFloat) -> some View {
        GeometryReader { geo in
            // 标题 / 作者 / 简介：底边停在播放条上沿之上，避免被控制器盖住。
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                collectionCopy
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            .frame(width: copyWidth,
                   height: copyHeight(column: geo.size, topInset: geo.safeAreaInsets.top),
                   alignment: .bottom)
        }
    }

    private func flowLandscapeArtwork(size: CGSize) -> some View {
        coverArt(size: size)
            .mask {
                flowEdgeFade(.leading, .trailing, softenRight: true)
                    .mask {
                        if portraitSquareCover {
                            flowEdgeFade(.top, .bottom)
                        } else {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.14),
                                .init(color: .black, location: 0.57),
                                .init(color: .black.opacity(0.80), location: 0.69),
                                .init(color: .black.opacity(0.24), location: 0.86),
                                .init(color: .clear, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                    }
            }
    }

    private func flowEdgeFade(_ start: UnitPoint, _ end: UnitPoint, softenRight: Bool = false) -> some View {
        let trailing: [Gradient.Stop] = softenRight ? [
            .init(color: .black, location: 0.89),
            .init(color: .black.opacity(0.95), location: 0.905),
            .init(color: .black.opacity(0.82), location: 0.92),
            .init(color: .black.opacity(0.57), location: 0.94),
            .init(color: .black.opacity(0.30), location: 0.96),
            .init(color: .black.opacity(0.09), location: 0.98),
            .init(color: .black.opacity(0.02), location: 0.99),
            .init(color: .clear, location: 1)
        ] : [
            .init(color: .black, location: 0.92),
            .init(color: .black.opacity(0.84), location: 0.94),
            .init(color: .black.opacity(0.16), location: 0.98),
            .init(color: .clear, location: 1)
        ]
        return LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.16), location: 0.02),
            .init(color: .black.opacity(0.84), location: 0.06),
            .init(color: .black, location: 0.08)
        ] + trailing, startPoint: start, endPoint: end)
    }

    private func landscapeArtwork(side: CGFloat) -> some View {
        coverArt(size: CGSize(width: side, height: side))
            .mask {
                edgeFade(.leading, .trailing)
                    .mask {
                        // 底部直接渐隐到透明，由底层统一页面背景承接，避免主题色过渡时出现分层硬边。
                        LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black.opacity(0.28), location: 0.022),
                            .init(color: .black.opacity(0.55), location: 0.047),
                            .init(color: .black.opacity(0.80), location: 0.074),
                            .init(color: .black, location: 0.105),
                            .init(color: .black, location: 0.32),
                            .init(color: .black.opacity(0.30), location: 0.71),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
            }
    }

    /// 横屏封面边长：屏幕顶 → 播放条**底部**（屏幕坐标），封面底边与控制器底边齐平，
    /// 边长比原来（到中线）多出半个控制器的高度，宽度同步变大、右半跟着右移。
    private func landscapeSide(available: CGFloat, topInset: CGFloat, fallback: CGFloat) -> CGFloat {
        guard let frame = miniPlayerFrame, frame.maxY > 0 else { return fallback }
        let side = frame.maxY
        // 极端窄屏时别把右半挤没：最多占可用宽度的 62%。
        return min(side, max(120, available * 0.62))
    }

    /// 保留按播放控制器中线计算的文字块宽度，不改变换行。
    private func landscapeCopyWidth(available: CGFloat, fallback: CGFloat) -> CGFloat {
        guard let frame = miniPlayerFrame, frame.midY > 0 else { return fallback }
        return min(frame.midY, max(120, available * 0.62))
    }

    @ViewBuilder
    private var landscapeActions: some View {
        if showsCoverFlow {
            // 和安卓一致：当前歌曲在这张歌单里时，右上角出现定位键，
            // 点了把整排封面滚到它。
            Button {
                guard let index = coverFlowCurrentIndex else { return }
                coverFlowFocusRequest = coverFlowItems[index].id
                coverFlowFocusNonce += 1
                coverFlowFocus(index)
            } label: {
                Label("定位当前歌曲", systemImage: "scope")
            }
            .labelStyle(.iconOnly)
            .disabled(coverFlowCurrentIndex == nil)
            .opacity(coverFlowCurrentIndex == nil ? 0 : 1)
            .allowsHitTesting(coverFlowCurrentIndex != nil)
            .accessibilityIdentifier("collection-locate-current")
        } else if let locateCurrent {
            // 三种渐变封面的横屏：定位键同样放在导航栏右上角，
            // 页面右下角那颗旧的收起来，四种风格入口一致。
            Button(action: locateCurrent) {
                Label("定位当前歌曲", systemImage: "scope")
            }
            .labelStyle(.iconOnly)
            .disabled(!canLocateCurrent)
            .opacity(canLocateCurrent ? 1 : 0)
            .allowsHitTesting(canLocateCurrent)
            .accessibilityIdentifier("collection-locate-current")
        }
        Button(action: shuffle) {
            Label("随机播放", systemImage: "shuffle")
        }
        .labelStyle(.iconOnly)
        .tint(player.shuffleEnabled ? Theme.accent : nil)
        .disabled(!canPlay)
        .accessibilityIdentifier("collection-shuffle")
        Button(action: play) {
            Label("播放全部", systemImage: "play.fill")
        }
        .labelStyle(.iconOnly)
        .disabled(!canPlay)
        .dualPlaylistMenu(play)
        Button { favorite?() } label: {
            Label(isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? "heart.fill" : "heart")
        }
        .labelStyle(.iconOnly)
        .disabled(favorite == nil)
        if let search {
            Button(action: search) {
                Label(searchLabel, systemImage: "magnifyingglass")
            }
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("playlistSearchButton")
        }
    }

    /// 文字块可用的高度：屏幕顶到播放条上沿，再留 12pt 间隙。
    private func copyHeight(column: CGSize, topInset: CGFloat) -> CGFloat {
        guard let frame = miniPlayerFrame, frame.minY > 0 else {
            return max(120, column.height - Theme.Layout.FloatingChrome.miniPlayerHeight - 12)
        }
        // 播放条上沿再让 8pt，文字才不会被压在控制器下面。
        return max(120, frame.minY - topInset - 8)
    }

    /// 边缘淡出：横屏封面左右各让出一小段，多段插值让过渡更软。
    private func edgeFade(_ start: UnitPoint, _ end: UnitPoint) -> some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.28), location: 0.022),
            .init(color: .black.opacity(0.55), location: 0.047),
            .init(color: .black.opacity(0.80), location: 0.074),
            .init(color: .black, location: 0.105),
            .init(color: .black, location: 0.895),
            .init(color: .black.opacity(0.80), location: 0.926),
            .init(color: .black.opacity(0.55), location: 0.953),
            .init(color: .black.opacity(0.28), location: 0.978),
            .init(color: .clear, location: 1)
        ], startPoint: start, endPoint: end)
    }

    private func coverArt(size: CGSize) -> some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var collectionCopy: some View {
        let titleColor: Color = if !hasPalette {
            Color.primary
        } else if portraitSquareCover {
            palette.isLight ? Color.black : Color.white
        } else {
            palette.secondary
        }
        return VStack(spacing: landscapeLeftWidth == nil ? (portraitSquareCover ? 8 : 13) : 7) {
            Text(title)
                .font(.system(size: landscapeLeftWidth == nil ? 28 : 24, weight: .bold))
                .lineLimit(landscapeLeftWidth == nil && !portraitSquareCover ? nil : 2)
                .foregroundStyle(titleColor)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            let hasDescription = !(description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if author?.isEmpty == false || (!hasDescription && editDescription != nil) {
                HStack(spacing: 5) {
                    if let author, !author.isEmpty {
                        Text(verbatim: "by").foregroundStyle(.secondary)
                        if let authorLink {
                            NavigationLink(value: authorLink) { Text(author).foregroundStyle(.primary) }
                                .buttonStyle(.plain)
                        } else { Text(author).lineLimit(1) }
                    }
                    if !hasDescription, let editDescription {
                        Button(action: editDescription) {
                            Image(systemName: "arrow.right")
                                .font(.footnote)
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("打开歌单编辑")
                    }
                }
                .font(.subheadline)
            }
            if let description, hasDescription {
                Button {
                    if let editDescription { editDescription() } else { showDescription = true }
                } label: {
                    HStack(spacing: 5) {
                        Text(description.replacingOccurrences(of: "\n", with: " "))
                            .lineLimit(2)
                            .multilineTextAlignment(portraitSquareCover ? .center : .leading)
                        Image(systemName: "arrow.right")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看简介")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var actionPills: some View {
        let playForeground = hasPalette ? palette.primary : Platform.windowBackgroundColor
        let playBackground = hasPalette ? heroAccent : Color.primary.opacity(0.18)
        let favoriteBackground = hasPalette ? palette.secondary.opacity(0.12) : Color.primary.opacity(0.08)
        // 排布与安卓 heroPills 一致：播放居中，收藏在左、随机在右，两颗粒都是正圆。
        return HStack(spacing: 10) {
            Button { favorite?() } label: {
                Image(systemName: isFavorite ? "heart.fill" : "heart")
                    .foregroundStyle(isFavorite ? (Theme.isQQActive ? Theme.heartColor : (hasPalette ? palette.secondary : Color.primary)) : Color.primary)
                    .frame(width: 44, height: 44)
                    .background { collectionRoundGlassSurface(fallback: favoriteBackground) }
            }
            .disabled(favorite == nil)
            .opacity(favorite == nil ? 0.5 : 1)
            .accessibilityLabel(isFavorite ? "取消收藏" : "收藏")
            Button(action: play) {
                Image(systemName: "play.fill")
                    .foregroundStyle(playForeground)
                    .frame(width: 90, height: 44)
                    .background { playPillSurface(playBackground) }
            }
            .disabled(!canPlay)
            .opacity(canPlay ? 1 : 0.5)
            .accessibilityLabel("播放全部")
            .dualPlaylistMenu(play)
            CollectionShuffleButton(enabled: canPlay, fallback: favoriteBackground, action: shuffle)
        }
        .font(.system(size: 21, weight: .medium))
        .buttonStyle(.pressable)
        .padding(.top, 6)
    }

    /// 播放胶囊：底材同样换成液态玻璃，但把封面取到的强调色作为 tint 带进去，
    /// 所以颜色还是跟着封面走，只是从实心变成了玻璃。
    @ViewBuilder
    private func playPillSurface(_ accent: Color) -> some View {
        if #available(iOS 26.0, *) {
            Rectangle().fill(.clear).appGlassEffect(.regular.tint(accent).interactive(), in: Capsule(), tint: accent)
        } else {
            Color.clear.appMaterial(accent, in: Capsule(), tint: accent)
        }
    }

    private var squarePlaylistHero: some View {
        VStack(spacing: 0) {
            // 封面底部通过 alpha 遮罩平滑渐隐至完全透明，直接露出下方统一页面背景色，
            // 彻底消除 SwiftUI 叠加 LinearGradient 在主题色动画/加载首帧时出现的上下分层硬边闪烁。
            coverArt(size: CGSize(width: width, height: width))
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.54),
                        .init(color: .black.opacity(0.86), location: 0.66),
                        .init(color: .black.opacity(0.56), location: 0.77),
                        .init(color: .black.opacity(0.24), location: 0.88),
                        .init(color: .black.opacity(0.06), location: 0.95),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .overlay(alignment: .bottom) {
                    collectionCopy
                        .padding(.horizontal, 20)
                        .padding(.bottom, 14)
                }
            actionPills
                .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity)
    }

    private var hero: some View {
        VStack(spacing: 13) {
            collectionCopy
            actionPills
        }
        .padding(.horizontal, 20)
        .padding(.top, coverHeight * 0.76)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            coverArt(size: CGSize(width: width, height: coverHeight))
                .overlay(alignment: .top) {
                    if hasPalette {
                        LinearGradient(stops: [
                            .init(color: (style == .dimmed ? Color.black : palette.primary).opacity(0.28), location: 0),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                        .frame(height: coverHeight * 0.34)
                    }
                }
                // 竖屏：底部直接渐隐到透明，与页面统一底色严丝合缝，过渡期不会出现上下分层。
                .mask {
                    LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.62),
                        .init(color: .black.opacity(0.94), location: 0.67),
                        .init(color: .black.opacity(0.72), location: 0.73),
                        .init(color: .black.opacity(0.40), location: 0.79),
                        .init(color: .black.opacity(0.16), location: 0.85),
                        .init(color: .black.opacity(0.04), location: 0.93),
                        .init(color: .clear, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .frame(width: width, height: coverHeight)
        }
    }
}

/// 收藏和随机共用同一种圆形玻璃；旧系统保留半透明填充。
@ViewBuilder
func collectionRoundGlassSurface(fallback: Color = Color.primary.opacity(0.06)) -> some View {
    if #available(iOS 26.0, *) {
        Circle().fill(.clear).appGlassEffect(.regular.interactive(), in: Circle())
    } else {
        Color.clear.appMaterial(fallback, in: Circle())
    }
}

struct CollectionShuffleButton: View {
    let enabled: Bool
    @EnvironmentObject private var player: PlayerService
    var fallback: Color = Color.primary.opacity(0.06)
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "shuffle")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(player.shuffleEnabled ? Theme.accent : Color.primary)
                .frame(width: 44, height: 44)
                .background { collectionRoundGlassSurface(fallback: fallback) }
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityLabel("随机播放")
        .accessibilityIdentifier("collection-shuffle")
    }
}

/// Avoids forcing `toolbarColorScheme` on iOS 26+ Liquid Glass, where overriding
/// the shared navigation bar scheme causes top buttons to flash light/dark on
/// push and pop transitions.
private struct CollectionNavigationBarScheme: ViewModifier {
    let scheme: ColorScheme?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content.toolbarColorScheme(scheme, for: .navigationBar)
        }
    }
}

/// A single curved field under both columns keeps the cover-to-list transition continuous.
private struct CollectionFlowBackdrop: View {
    let edges: [[SIMD3<Double>]]
    let isLight: Bool
    let cover: CGRect

    private struct Input: Equatable {
        let edges: [[SIMD3<Double>]]
        let isLight: Bool
        let cover: CGRect
        let viewport: CGSize
    }

    @State private var texture: CGImage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            let input = Input(edges: edges, isLight: isLight, cover: cover, viewport: geo.size)
            Color.clear
                .overlay {
                    if let texture {
                        flowImage(texture)
                            .overlay {
                                if !reduceMotion {
                                    TimelineView(.animation(minimumInterval: 1 / 30, paused: scenePhase != .active)) { timeline in
                                        // 流光：走闭合椭圆（x=±4.2%、y=±2.8%），9s 一圈匀速推进。
                                        // 相位 0 与 2π 完全重合，首尾帧一致，循环接缝不可见；缩放 1.14 兜住极值边缘。
                                        let time = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 9)
                                        let phase = time / 9 * 2 * .pi
                                        flowImage(texture)
                                            .scaleEffect(1.14)
                                            .offset(x: input.viewport.width * 0.042 * CGFloat(sin(phase)),
                                                    y: input.viewport.height * 0.028 * CGFloat(-cos(phase)))
                                    }
                                    .mask { motionMask(viewport: input.viewport) }
                                }
                            }
                            .clipped()
                            .compositingGroup()
                            .opacity(0.94)
                    }
                }
                .task(id: input) {
                    texture = ArtworkPalette.flowTexture(input.edges, viewport: input.viewport,
                                                         cover: input.cover, isLight: input.isLight)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func flowImage(_ texture: CGImage) -> some View {
        Image(decorative: texture, scale: 1)
            .resizable()
            .interpolation(.high)
    }

    private func motionMask(viewport: CGSize) -> some View {
        // Fully transparent over the cover; blend the moving copy in only beyond its edges.
        let x = min(1, max(0, cover.maxX / max(1, viewport.width)))
        let y = min(1, max(0, cover.maxY / max(1, viewport.height)))
        return ZStack {
            LinearGradient(stops: [.init(color: .clear, location: x),
                                   .init(color: .black, location: min(1, x + 0.18))],
                           startPoint: .leading, endPoint: .trailing)
            LinearGradient(stops: [.init(color: .clear, location: y),
                                   .init(color: .black, location: min(1, y + 0.18))],
                           startPoint: .top, endPoint: .bottom)
        }
    }
}
#endif
