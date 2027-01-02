#if os(iOS)
import SwiftUI
import UIKit

/// 底部板块栏：
/// • iOS 26+ 使用系统原生 `UITabBarController` 渲染原生 Liquid Glass 选中玻璃球
///   （带系统私有色散边缘、凸面透镜放大与物理粘滞形变），并通过安全区抵消与胶囊外框补偿
///   使原生胶囊 1:1 精确贴合 Antunes 原有的 `navTargetWidth × 64` 槽位；
/// • iOS < 26 回退到自定义磨砂胶囊实现。
struct GlassTabBar: View {
    static let radioImage = UIGraphicsImageRenderer(size: CGSize(width: 23, height: 23)).image { renderer in
        let c = renderer.cgContext
        c.fillEllipse(in: CGRect(x: 0, y: 0, width: 23, height: 23))
        c.setBlendMode(.clear)
        c.setLineWidth(1.55)
        c.setLineCap(.round)
        for radius: CGFloat in [4, 7, 10] {
            c.addArc(center: CGPoint(x: 6.5, y: 11.5), radius: radius, startAngle: -0.66, endAngle: 0.66, clockwise: false)
            c.strokePath()
        }
    }.withRenderingMode(.alwaysTemplate)

    /// Safari 的 Tab 会自动填充 SF Symbols。复用默认底栏的模板图，
    /// 只去掉为无文字胶囊补偿的垂直偏移。
    @available(iOS 26.0, *)
    static func safariThinIcon(_ symbol: String, selected: Bool) -> Image {
        typealias Icons = NativeGlassTabBarRepresentable.Coordinator
        let name = selected ? Icons.filledSymbol(for: symbol) : symbol
        guard let glyph = Icons.renderedIconOnlyArtwork(symbol: name, pointSize: 23) else {
            return Image(systemName: name)
        }
        return Image(uiImage: glyph.withAlignmentRectInsets(.zero)).renderingMode(.template)
    }

    struct Item: Identifiable {
        let tab: IOSTab
        let title: String
        let icon: String
        var id: IOSTab { tab }
    }

    let items: [Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @AppStorage("tabBarShowsLabels") private var showsLabels = false
    @Environment(\.colorScheme) private var colorScheme

    var forceLabels = false
    @AppStorage("customGlass") private var customGlass = false

    var body: some View {
        if #available(iOS 26.0, *), customGlass {
            LegacyGlassTabBar(items: items, selection: $selection, onReselect: onReselect, forceLabels: forceLabels)
                .background { AnyuGlassSurface(shape: Capsule()) }
        } else if #available(iOS 26.0, *) {
            NativeGlassTabBarRepresentable(
                items: items,
                selection: $selection,
                showsLabels: showsLabels,
                accentColor: UIColor(Theme.accent),
                colorScheme: colorScheme,
                onReselect: onReselect
            )
        } else {
            LegacyGlassTabBar(items: items, selection: $selection, onReselect: onReselect)
        }
    }
}

// MARK: - iOS 26+ Native UITabBar Liquid Glass Bridge

@available(iOS 26.0, *)
private struct NativeGlassTabBarRepresentable: UIViewControllerRepresentable {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    let showsLabels: Bool
    let accentColor: UIColor
    let colorScheme: ColorScheme
    let onReselect: (IOSTab) -> Void
    // Only the vertical host needs counter-rotated icons and a press observer.
    var verticalPress: Binding<Bool>? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    private static let isIOS26 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26

    func makeUIViewController(context: Context) -> ContainerController {
        let container = ContainerController()
        if Self.isIOS26 {
            let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
            container.overrideUserInterfaceStyle = style
            container.tabController.overrideUserInterfaceStyle = style
            container.tabController.tabBar.overrideUserInterfaceStyle = style
            container.updateIOS26Backing(isDark: colorScheme == .dark)
        }
        container.tabController.delegate = context.coordinator
        if verticalPress != nil {
            let hold = UILongPressGestureRecognizer(target: context.coordinator,
                                                     action: #selector(Coordinator.observeHold(_:)))
            hold.minimumPressDuration = 0.18
            hold.allowableMovement = .greatestFiniteMagnitude
            hold.cancelsTouchesInView = false
            hold.delaysTouchesBegan = false
            hold.delaysTouchesEnded = false
            hold.delegate = context.coordinator
            container.view.addGestureRecognizer(hold)
        }
        context.coordinator.sync(controller: container.tabController, parent: self)
        return container
    }

    func updateUIViewController(_ container: ContainerController, context: Context) {
        context.coordinator.parent = self
        if Self.isIOS26 {
            let style: UIUserInterfaceStyle = colorScheme == .dark ? .dark : .light
            container.updateIOS26Backing(isDark: colorScheme == .dark)
            if container.overrideUserInterfaceStyle != style
                || container.tabController.overrideUserInterfaceStyle != style
                || container.tabController.tabBar.overrideUserInterfaceStyle != style {
                container.overrideUserInterfaceStyle = style
                container.tabController.overrideUserInterfaceStyle = style
                container.tabController.tabBar.overrideUserInterfaceStyle = style
                container.tabController.tabBar.setNeedsLayout()
            }
        }
        let rebuilt = context.coordinator.sync(controller: container.tabController, parent: self)
        if rebuilt {
            container.invalidateBarMeasurement()
        }
    }

    /// 外层容器控制器：抵消系统传进来的安全区（避免底部 34pt Home Indicator 干扰），
    /// 并将 `LockedTabBarController` 铺满 SwiftUI 给定的 `navTargetWidth × 64` 槽位。
    final class ContainerController: UIViewController {
        let tabController = LockedTabBarController()
        /// iOS 26.x 专用胶囊底衬：固定 UITabBar 背后的采样亮度，防止深色封面/壁纸
        /// 导致原生 Liquid Glass 胶囊在浅色模式下翻黑、或在深色模式下翻白。
        private var ios26BackingView: UIView?

        func invalidateBarMeasurement() {
            tabController.invalidateBarMeasurement()
        }

        func updateIOS26Backing(isDark: Bool) {
            let backing: UIView
            if let existing = ios26BackingView {
                backing = existing
            } else {
                let v = UIView()
                v.isUserInteractionEnabled = false
                v.clipsToBounds = true
                v.layer.cornerCurve = .continuous
                ios26BackingView = v
                if isViewLoaded {
                    view.insertSubview(v, at: 0)
                }
                backing = v
            }
            backing.backgroundColor = IOS26DockPalette.uiBackingColor(isDark: isDark)
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.clipsToBounds = false

            if let backing = ios26BackingView, backing.superview == nil {
                view.insertSubview(backing, at: 0)
            }

            addChild(tabController)
            // 锁定 traitOverrides 为竖屏 iPhone 规格，防止横屏（verticalSizeClass == .compact
            // 或 Pro Max 横屏 horizontalSizeClass == .regular）时系统原生 UITabBar 自动缩小或变样。
            tabController.traitOverrides.horizontalSizeClass = .compact
            tabController.traitOverrides.verticalSizeClass = .regular
            view.addSubview(tabController.view)
            tabController.didMove(toParent: self)
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            cancelParentSafeArea()
            view.setNeedsLayout()
        }

        private func cancelParentSafeArea() {
            let parentInsets = view.safeAreaInsets
            let neg = UIEdgeInsets(
                top: -parentInsets.top,
                left: -parentInsets.left,
                bottom: -parentInsets.bottom,
                right: -parentInsets.right
            )
            if tabController.additionalSafeAreaInsets != neg {
                tabController.additionalSafeAreaInsets = neg
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            cancelParentSafeArea()
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }
            if let backing = ios26BackingView {
                if backing.frame != bounds {
                    backing.frame = bounds
                }
                let radius = bounds.height / 2
                if backing.layer.cornerRadius != radius {
                    backing.layer.cornerRadius = radius
                }
            }
            if tabController.view.frame != bounds {
                tabController.view.frame = bounds
            }
        }
    }

    /// 继承 `UITabBarController`，在 `super.viewDidLayoutSubviews()` 之后立刻无动画钉死 `tabBar.frame`，
    /// 并通过 KVO 实时守卫 `tabBar.center` / `tabBar.bounds`，杜绝展开或拖动期间任何一帧的向上闪烁。
    final class LockedTabBarController: UITabBarController {
        private var isAdjusting = false
        private var lastMeasuredSize: CGSize = .zero
        private var lastMeasuredSafeAreaInsets: UIEdgeInsets?
        private var lockedBarFrame: CGRect?
        private var frameObserver: NSKeyValueObservation?
        private var centerObserver: NSKeyValueObservation?

        func invalidateBarMeasurement() {
            lastMeasuredSize = .zero
            lastMeasuredSafeAreaInsets = nil
            lockedBarFrame = nil
            viewIfLoaded?.setNeedsLayout()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            // 全屏播放页下滑收回时，呈现转场会临时改变下层的安全区：
            // 原生胶囊 platter 在 tabBar 内部按安全区上抬，槽位尺寸却没变，
            // 只钉旧 frame 就会错位压到迷你播放条上。安全区一变就重新测量。
            view.setNeedsLayout()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            configureTransparentSurface()
            installPositionGuards()
        }

        private func configureTransparentSurface() {
            view.backgroundColor = .clear
            view.clipsToBounds = false
            tabBar.clipsToBounds = false
        }

        private func withoutImplicitAnimation(_ updates: () -> Void) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation(updates)
            CATransaction.commit()
        }

        private func applyPinnedFrame(_ locked: CGRect) {
            withoutImplicitAnimation {
                tabBar.layer.removeAnimation(forKey: "position")
                tabBar.layer.removeAnimation(forKey: "bounds")
                if tabBar.frame != locked {
                    tabBar.frame = locked
                }
            }
        }

        private func installPositionGuards() {
            frameObserver = tabBar.observe(\.frame, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.enforceLockedFrameIfNeeded() }
            }
            centerObserver = tabBar.observe(\.center, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.enforceLockedFrameIfNeeded() }
            }
        }

        private func enforceLockedFrameIfNeeded() {
            // 安全区已变但还没重新测量：别把旧 frame 钉回去，等布局重测。
            guard lastMeasuredSafeAreaInsets == viewIfLoaded?.safeAreaInsets else {
                viewIfLoaded?.setNeedsLayout()
                return
            }
            guard !isAdjusting,
                  let locked = lockedBarFrame,
                  isSameMeasuredSize(view.bounds.size),
                  tabBar.frame != locked else { return }
            isAdjusting = true
            defer { isAdjusting = false }
            applyPinnedFrame(locked)
        }

        private func isSameMeasuredSize(_ size: CGSize) -> Bool {
            abs(lastMeasuredSize.width - size.width) < 0.5
                && abs(lastMeasuredSize.height - size.height) < 0.5
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard !isAdjusting else { return }
            isAdjusting = true
            defer { isAdjusting = false }

            configureTransparentSurface()
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }

            // 尺寸与安全区都未变且已锁死：无动画直接钉回 lockedBarFrame，
            // 拦截系统在展开后或拖动时的任何跳动。安全区变了（播放页
            // 呈现/收回转场）必须往下重新测量 platter 偏差再锁。
            if let locked = lockedBarFrame, isSameMeasuredSize(bounds.size),
               lastMeasuredSafeAreaInsets == view.safeAreaInsets {
                applyPinnedFrame(locked)
                return
            }

            // 尺寸初次确定或改变时，无动画测量静止态原生胶囊 platter 的系统默认留白与垂直偏差并锁死。
            withoutImplicitAnimation {
                let baseH = max(tabBar.sizeThatFits(bounds.size).height, bounds.height)
                tabBar.frame = CGRect(x: 0, y: (bounds.height - baseH) / 2, width: bounds.width, height: baseH)
                tabBar.layoutIfNeeded()

                var resolved = tabBar.frame
                if let platterRect = findPlatterFrame(in: tabBar, relativeTo: view, targetWidth: bounds.width) {
                    let leftInset = max(0, platterRect.minX)
                    let rightInset = max(0, bounds.width - platterRect.maxX)
                    let dy = bounds.midY - platterRect.midY
                    resolved = CGRect(
                        x: tabBar.frame.minX - leftInset,
                        y: tabBar.frame.minY + dy,
                        width: tabBar.frame.width + leftInset + rightInset,
                        height: tabBar.frame.height
                    )
                    tabBar.frame = resolved
                    tabBar.layoutIfNeeded()
                }
                lastMeasuredSize = bounds.size
                lastMeasuredSafeAreaInsets = view.safeAreaInsets
                lockedBarFrame = resolved
            }
        }

        private func findPlatterFrame(in root: UIView, relativeTo target: UIView, targetWidth: CGFloat) -> CGRect? {
            var candidates: [CGRect] = []
            func walk(_ v: UIView, depth: Int) {
                guard depth <= 5, !v.isHidden, v.alpha > 0.01 else { return }
                let rect = v.convert(v.bounds, to: target)
                let isCapsuleSized = rect.width > targetWidth * 0.45
                    && rect.width <= targetWidth + 4
                    && rect.height >= 44
                    && rect.height <= 72
                if depth > 0, isCapsuleSized {
                    let cls = String(describing: type(of: v)).lowercased()
                    if v.layer.cornerRadius >= 20 || cls.contains("platter") || cls.contains("glass") || cls.contains("background") {
                        candidates.append(rect)
                    }
                }
                for sub in v.subviews {
                    walk(sub, depth: depth + 1)
                }
            }
            walk(root, depth: 0)
            return candidates.min(by: { $0.width < $1.width })
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITabBarControllerDelegate, UIGestureRecognizerDelegate {
        var parent: NativeGlassTabBarRepresentable

        // Observe the hold only. UIKit owns the refracting selection lens and drag.
        @objc func observeHold(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began: parent.verticalPress?.wrappedValue = true
            case .ended, .cancelled, .failed: parent.verticalPress?.wrappedValue = false
            default: break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        private var configuredTabs: [IOSTab] = []
        private var configuredShowsLabels: Bool?
        private var configuredAccentHex: String = ""
        private var configuredIcons: [String] = []
        private static var iconCache: [String: UIImage] = [:]

        init(parent: NativeGlassTabBarRepresentable) {
            self.parent = parent
        }

        @discardableResult
        func sync(controller: UITabBarController, parent: NativeGlassTabBarRepresentable) -> Bool {
            let style: UIUserInterfaceStyle = parent.colorScheme == .dark ? .dark : .light
            // UITabBar 是独立的 UIKit 玻璃表面，只在底栏内部同步外观。
            if controller.overrideUserInterfaceStyle != style { controller.overrideUserInterfaceStyle = style }
            if controller.tabBar.overrideUserInterfaceStyle != style {
                controller.tabBar.overrideUserInterfaceStyle = style
            }
            controller.tabBar.tintColor = parent.accentColor
            if NativeGlassTabBarRepresentable.isIOS26 {
                // iOS 26.x 使用显式非自适应前景色，防止 Liquid Glass vibrancy 随背后封面翻转图标颜色。
                controller.tabBar.unselectedItemTintColor = IOS26DockPalette.uiPrimaryForeground(
                    isDark: parent.colorScheme == .dark
                )
            } else {
                controller.tabBar.unselectedItemTintColor = UIColor.label
            }

            let nextTabs = parent.items.map(\.tab)
            let accentHex = parent.accentColor.description
            let icons = parent.items.map(\.icon)
            let needsRebuild = configuredTabs != nextTabs || configuredIcons != icons || configuredShowsLabels != parent.showsLabels

            if needsRebuild {
                configuredTabs = nextTabs
                configuredIcons = icons
                configuredShowsLabels = parent.showsLabels
                configuredAccentHex = accentHex

                let vcs: [UIViewController] = parent.items.map { item in
                    let vc = UIViewController()
                    vc.view.backgroundColor = .clear
                    vc.view.isUserInteractionEnabled = false
                    vc.tabBarItem = makeTabBarItem(item: item, showsLabels: parent.showsLabels)
                    return vc
                }
                controller.setViewControllers(vcs, animated: false)
            } else if configuredAccentHex != accentHex {
                configuredAccentHex = accentHex
                controller.tabBar.tintColor = parent.accentColor
            }

            if let targetIndex = nextTabs.firstIndex(of: parent.selection),
               controller.selectedIndex != targetIndex {
                controller.selectedIndex = targetIndex
            }
            return needsRebuild
        }

        private func makeTabBarItem(item: GlassTabBar.Item, showsLabels: Bool) -> UITabBarItem {
            let labelText = Self.title(for: item.tab)
            if showsLabels {
                let normalImage = item.icon == "dot.radiowaves.right" ? Self.radioIcon : UIImage(systemName: item.icon)
                let filledName = Self.filledSymbol(for: item.icon)
                let selectedImage = item.icon == "dot.radiowaves.right" ? normalImage : (UIImage(systemName: filledName) ?? normalImage)
                let tabItem = UITabBarItem(title: labelText, image: normalImage, selectedImage: selectedImage)
                tabItem.accessibilityLabel = labelText
                tabItem.accessibilityIdentifier = "section-tab-\(item.tab.rawValue)"
                return tabItem
            } else {
                // 保持 Antunes 原有 23pt semibold 图标（未选中空心 / 选中实心），用 \u{00A0} 占位保持胶囊高度。
                let filledName = Self.filledSymbol(for: item.icon)
                let vertical = parent.verticalPress != nil
                let normalImg = Self.renderedIconOnlyArtwork(symbol: item.icon, pointSize: 23, vertical: vertical)
                let selectedImg = Self.renderedIconOnlyArtwork(symbol: filledName, pointSize: 23, vertical: vertical) ?? normalImg
                let tabItem = UITabBarItem(title: "\u{00A0}", image: normalImg, selectedImage: selectedImg)
                tabItem.imageInsets = UIEdgeInsets(top: 6, left: 0, bottom: -6, right: 0)
                tabItem.accessibilityLabel = labelText
                tabItem.accessibilityIdentifier = "section-tab-\(item.tab.rawValue)"
                return tabItem
            }
        }

        fileprivate static func filledSymbol(for symbol: String) -> String {
            switch symbol {
            case "house": return "house.fill"
            case "square.grid.2x2": return "square.grid.2x2.fill"
            case "person": return "person.fill"
            default: return symbol
            }
        }

        @MainActor
        private static func title(for tab: IOSTab) -> String {
            switch tab {
            case .home: return String(localized: "推荐", bundle: AppLanguage.bundle)
            case .explore: return AccountStore.shared.activePlatform.isExtraPlatform ? String(localized: "探索", bundle: AppLanguage.bundle) : String(localized: "精选", bundle: AppLanguage.bundle)
            case .fm: return String(localized: "漫游", bundle: AppLanguage.bundle)
            case .search: return String(localized: "搜索", bundle: AppLanguage.bundle)
            case .library: return String(localized: "我的", bundle: AppLanguage.bundle)
            }
        }

        private static var radioIcon: UIImage { GlassTabBar.radioImage }

        fileprivate static func renderedIconOnlyArtwork(symbol: String, pointSize: CGFloat, vertical: Bool = false) -> UIImage? {
            let key = "\(symbol)_\(Int(pointSize))_\(vertical)"
            if let cached = iconCache[key] { return cached }
            let glyph = (symbol == "dot.radiowaves.right" ? Image(uiImage: Self.radioIcon) : Image(systemName: symbol))
                .font(.system(size: pointSize, weight: .semibold))
                .foregroundStyle(.black)
            let renderer = ImageRenderer(content: Group {
                if vertical {
                    glyph.frame(width: 30, height: 30).rotationEffect(.degrees(-90))
                } else {
                    glyph
                }
            })
            renderer.scale = 3
            guard let base = renderer.uiImage?.withRenderingMode(.alwaysTemplate) else { return nil }
            let insets = UIEdgeInsets(top: -7, left: 0, bottom: 7, right: 0)
            let aligned = base.withAlignmentRectInsets(insets)
            iconCache[key] = aligned
            return aligned
        }

        func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
            guard let index = tabBarController.viewControllers?.firstIndex(of: viewController),
                  index < parent.items.count else { return true }
            let tab = parent.items[index].tab
            if viewController === tabBarController.selectedViewController {
                parent.onReselect(tab)
                return false
            }
            return true
        }

        func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
            guard let index = tabBarController.viewControllers?.firstIndex(of: viewController),
                  index < parent.items.count else { return }
            let tab = parent.items[index].tab
            if parent.selection != tab {
                AppTouchFeedback.perform()
                parent.selection = tab
            }
        }
    }
}

/// The rail has the same unrotated 64pt slot as the horizontal dock.
/// Rotate the whole control, including its touch coordinates, then compensate
/// only the artwork. UIKit continues to own selection, reselect and dragging.
struct VerticalGlassRail: View {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    let onReselect: (IOSTab) -> Void
    let available: CGFloat

    @AppStorage("customGlass") private var customGlass = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var nativeHeld = false
    @GestureState private var fallbackHeld = false

    var body: some View {
        let thickness = Theme.Layout.FloatingChrome.tabBarHeight
        let ideal = max(thickness, CGFloat(items.count) * 56 + 8)
        let length = min(ideal, max(thickness, available))
        let lifted = !reduceMotion && (nativeHeld || fallbackHeld)
        // Keep the upper edge inside the viewport on short landscape screens.
        let liftScale = min(1.055, max(1, (available + 8) / length))
        bar
            .frame(width: length, height: thickness)
            .rotationEffect(.degrees(90))
            .frame(width: thickness, height: length)
            .scaleEffect(lifted ? liftScale : 1, anchor: .bottom)
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: lifted)
            .onChange(of: customGlass) { _ in nativeHeld = false }
    }

    @ViewBuilder private var bar: some View {
        if #available(iOS 26.0, *), !customGlass {
            NativeGlassTabBarRepresentable(
                items: items, selection: $selection, showsLabels: false,
                accentColor: UIColor(Theme.accent), colorScheme: colorScheme,
                onReselect: onReselect, verticalPress: $nativeHeld
            )
        } else {
            LegacyGlassTabBar(items: items, selection: $selection, onReselect: onReselect, vertical: true)
                .nativeGlassCapsule()
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.18, maximumDistance: .greatestFiniteMagnitude)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .updating($fallbackHeld) { phase, held, _ in
                            if case .second(true, _) = phase { held = true }
                        }
                )
        }
    }
}

// MARK: - iOS < 26 Fallback Tab Bar

private struct LegacyGlassTabBar: View {
    let items: [GlassTabBar.Item]
    @Binding var selection: IOSTab
    var onReselect: (IOSTab) -> Void = { _ in }

    @AppStorage("tabBarShowsLabels") private var showsLabels = false
    @Environment(\.colorScheme) private var colorScheme

    var forceLabels = false
    var vertical = false
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private let contentHeight: CGFloat = 56
    private let settle = Animation.spring(response: 0.35, dampingFraction: 0.82)

    var body: some View {
        GeometryReader { geo in
            let labels = !vertical && (showsLabels || forceLabels)
            let count = max(items.count, 1)
            let cellW = geo.size.width / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX
            let litIndex = isDragging
                ? min(max(Int(pillX / cellW), 0), count - 1)
                : selectedIndex

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.085))
                    .frame(width: max(cellW - 8, 44), height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)
                    // 只给旧版底栏自己的选中胶囊做弹簧动画。不要把 selection
                    // 的写入包进 withAnimation：那会把同一个 transaction 传给
                    // 各板块的 NavigationStack，低版本在淡出大标题时会连带做
                    // 垂直布局动画，旧标题下移约 6pt，和新标题上下错位。
                    // 板块本身的左右平移由 IOSMainWindow.page 的显式动画负责。
                    .animation(isDragging ? nil : settle, value: pillX)
                    .allowsHitTesting(false)

                HStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                        VStack(spacing: labels ? 3 : 0) {
                            if #available(iOS 26.0, *) {
                                SafariTabIcon(item: item, selected: offset == litIndex)
                                    .font(.system(size: 23, weight: .semibold))
                            } else {
                                (item.icon == "dot.radiowaves.right" ? Image(uiImage: GlassTabBar.radioImage) : Image(systemName: item.icon))
                                    .font(.system(size: 23, weight: .semibold))
                                    .symbolVariant(offset == litIndex ? .fill : .none)
                            }
                            if labels {
                                Text(item.title)
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .rotationEffect(.degrees(vertical ? -90 : 0))
                        .foregroundStyle(offset == litIndex ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.8)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(item.title))
                        .accessibilityIdentifier("section-tab-\(item.tab.rawValue)")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAddTraits(item.tab == selection ? .isSelected : [])
                        .accessibilityAction {
                            if item.tab == selection { onReselect(item.tab) }
                            else {
                                AppTouchFeedback.perform()
                                selection = item.tab
                            }
                        }
                    }
                }
                .animation(isDragging ? nil : settle, value: litIndex)
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging && abs(value.translation.width) < 8 { return }
                        isDragging = true
                        dragX = value.location.x
                    }
                    .onEnded { value in
                        guard !items.isEmpty, cellW > 0 else { return }
                        let idx = min(max(Int(value.location.x / cellW), 0), count - 1)
                        let tab = items[idx].tab
                        if tab != selection { AppTouchFeedback.perform() }
                        if isDragging {
                            selection = tab
                            dragX = nil
                        } else if tab == selection {
                            onReselect(tab)
                        } else {
                            selection = tab
                        }
                        isDragging = false
                    }
            )
        }
        .frame(height: contentHeight)
        .padding(innerInset)
    }
}

// MARK: - Shared Liquid Glass Modifiers

private struct IOS26DockLockedColorSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme? = nil
}

extension EnvironmentValues {
    /// 仅在 iOS 26.x 底栏与迷你播放器子树内设置，用于锁定原生 Liquid Glass 严格跟随主题深浅，
    /// 不随背后内容明暗自动翻色；默认 nil，不影响全局其他页面与控件。
    var ios26DockLockedColorScheme: ColorScheme? {
        get { self[IOS26DockLockedColorSchemeKey.self] }
        set { self[IOS26DockLockedColorSchemeKey.self] = newValue }
    }
}

/// iOS 26.x 底栏与迷你播放器统一色板：全部底栏样式（横式、竖式、歌词底栏、Safari 底栏）
/// 与迷你播放器共用同一套玻璃底色、磨砂通透度与前景色，严格跟随应用深浅主题，不受背后封面/壁纸干扰。
enum IOS26DockPalette {
    /// 供 .clear.tint(...) 使用的柔和玻璃着色（与 UITabBar 原生玻璃层叠加后保持一致通透度）。
    static func glassTint(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.08, opacity: 0.38)
            : Color(white: 0.96, opacity: 0.36)
    }

    /// 供迷你播放器 / 歌词胶囊 / 「词」圆钮使用的磨砂底衬，与 UITabBar 的自带磨砂 + 底衬视觉通透度对齐。
    static func frostedFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.08, opacity: 0.38)
            : Color(white: 0.96, opacity: 0.36)
    }

    /// 供原生 UITabBar 底层使用的底衬：既锁死采样亮度不翻色，又与迷你播放器保持一致的通透度。
    static func uiBackingColor(isDark: Bool) -> UIColor {
        isDark
            ? UIColor(white: 0.08, alpha: 0.56)
            : UIColor(white: 0.96, alpha: 0.52)
    }

    static func primaryForeground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(white: 0.96) : Color(white: 0.08)
    }

    static func secondaryForeground(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(white: 0.72) : Color(white: 0.35)
    }

    static func uiPrimaryForeground(isDark: Bool) -> UIColor {
        isDark ? UIColor(white: 0.96, alpha: 1) : UIColor(white: 0.08, alpha: 1)
    }
}

private struct NativeGlassShape<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.ios26DockLockedColorScheme) private var dockScheme

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let dockScheme {
                // iOS 26 的 .regular 玻璃会按背后像素亮度自动在黑白间翻色；
                // 使用锁定深浅的薄磨砂底 + 非自适应 .clear.tint(...)，
                // 既保留原生 Liquid Glass 折射/高光与按压交互，又与 UITabBar 保持一致的磨砂通透度。
                content
                    .foregroundStyle(IOS26DockPalette.primaryForeground(for: dockScheme))
                    .background {
                        ZStack {
                            shape.fill(.thinMaterial)
                            shape.fill(IOS26DockPalette.frostedFill(for: dockScheme))
                        }
                    }
                    .environment(\.colorScheme, dockScheme)
                    .appGlassEffect(.clear.tint(IOS26DockPalette.glassTint(for: dockScheme)).interactive(), in: shape)
            } else {
                content.appGlassEffect(.regular.interactive(), in: shape)
            }
        } else {
            content.appMaterial(.regularMaterial, in: shape)
        }
    }
}

private struct NativeGlassCircle: ViewModifier {
    @Environment(\.ios26DockLockedColorScheme) private var dockScheme

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            if let dockScheme {
                content
                    .foregroundStyle(IOS26DockPalette.primaryForeground(for: dockScheme))
                    .background {
                        ZStack {
                            Circle().fill(.thinMaterial)
                            Circle().fill(IOS26DockPalette.frostedFill(for: dockScheme))
                        }
                    }
                    .environment(\.colorScheme, dockScheme)
                    .appGlassEffect(.clear.tint(IOS26DockPalette.glassTint(for: dockScheme)).interactive(), in: Circle())
            } else {
                content.appGlassEffect(.regular.interactive(), in: Circle())
            }
        } else {
            content.appMaterial(.regularMaterial, in: Circle())
        }
    }
}

private struct GlassMorphID: ViewModifier {
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
    }
}

extension View {
    func nativeGlass(in shape: some Shape) -> some View {
        modifier(NativeGlassShape(shape: shape))
    }

    func nativeGlassCapsule() -> some View { nativeGlass(in: Capsule()) }
    func nativeGlassCircle() -> some View { modifier(NativeGlassCircle()) }
    func glassMorphID(_ id: String, in namespace: Namespace.ID) -> some View {
        modifier(GlassMorphID(id: id, namespace: namespace))
    }

    @ViewBuilder
    func glassMorphID(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            glassMorphID(id, in: namespace)
        } else {
            self
        }
    }
}

#endif
