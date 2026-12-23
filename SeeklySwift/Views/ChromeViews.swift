import SwiftUI
import UIKit

// MARK: - Scroll chrome (top category bar hide + bottom tab bar shrink)
//
// Root cause of the 1.0 bug: the offset probe was a GeometryReader inside
// the LazyVStack. Once it scrolled offscreen the lazy stack destroyed it,
// the preference value reset to the default 0, and handleScroll treated
// that as "back at top" and re-expanded — before the 70pt accumulation
// threshold could ever be reached. Chrome never hid.
//
// Fix: state lives in one controller owned by RootView; each tab's main
// list reports its offset via onScrollGeometryChange (iOS 18+), with a
// preference probe overlaid on the whole content stack (never lazy-
// destroyed) as the iOS 17 fallback.

// Ported from zhihu-minus-minus (huamurui/zhihu-minus-minus, GPL-3.0)
// src/hooks/useCollapsibleChromeScroll.ts + its use in src/app/(tabs)/index.tsx:
// top and bottom bars have SEPARATE offsets (topOffset / bottomOffset),
// each accumulated from the same scroll delta and clamped to its own hide
// distance (top: safe-area top + TOP_NAV_HEIGHT 50; bottom: safe-area
// bottom + BOTTOM_NAV_HEIGHT 64). lastScrollY is always updated to the
// newest position, so scrolling further while fully hidden stores no
// extra distance and reversing direction brings the bars back on the
// first frame. At the very top both offsets reset to 0. The top bar is
// translated up by topOffset with opacity = 1 - topOffset/hideDistance;
// the bottom bar in the original slides down by bottomOffset — here the
// same bottomOffset drives our shrink-to-small-capsule instead.
// No shared-progress value drives both bars anymore. See NOTICE.md.
@MainActor
final class ScrollChromeTopState: ObservableObject {
    @Published var isAtTop: Bool = true
}

@MainActor
final class ScrollChromeController: ObservableObject {
    /// One shared instance: RootView owns it as @StateObject, and the
    /// parameterless hidesBottomBar() modifier (used by pushed pages in
    /// other files) reaches the same controller through here.
    static let shared = ScrollChromeController()

    @Published var topOffset: CGFloat = 0
    @Published var bottomOffset: CGFloat = 0
    /// Number of pushed pages currently on screen (see hidesBottomBar()).
    /// RootView shows the bottom bar only while this is 0, i.e. on the
    /// five tab root pages.
    @Published var pushedDepth: Int = 0
    /// 离散状态：是否接近顶部（topOffset < 20）。独立 ObservableObject，
    /// 只在翻转时发布，供置顶轮播启停使用，不随每像素滚动广播。
    let topState = ScrollChromeTopState()
    var isAtTop: Bool { topState.isAtTop }
    var keyboardUp = false

    /// 缓存顶部安全区高度，避免滚动回调每帧遍历 connectedScenes。
    private var cachedTopInset: CGFloat?

    /// 动态计算顶栏完全移出屏幕所需的最小上移距离：
    /// 实时顶部安全区（灵动岛约 59–62pt）+ 当前顶栏高度
    /// （36–60pt，可调）+ 顶部间距（6pt）+ 阴影与描边余量
    /// （24pt）。旧版写死 109，顶栏调高后上移后仍露底边。
    /// 缩回开关关=固定时 topOffset 恒 0，不触发隐藏。
    var topHideDistance: CGFloat {
        if cachedTopInset == nil {
            cachedTopInset = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)?
                .safeAreaInsets.top
        }
        let topInset = cachedTopInset ?? 62
        return ceil(topInset + AppSettings.shared.topBarH + 6 + 24)
    }
    // insets.bottom (~34) + BOTTOM_NAV_HEIGHT (64)
    let bottomHideDistance: CGFloat = 98
    var bottomProgress: CGFloat { min(1, max(0, bottomOffset / bottomHideDistance)) }
    var topVisibility: CGFloat { min(1, max(0, 1 - topOffset / topHideDistance)) }

    /// Bottom-bar latch: once scrolling down has shrunk the bar all the
    /// way to the small capsule, scrolling (either direction) no longer
    /// changes bottomOffset. Only tapping the capsule
    /// (expandBottomBar) or switching tab (reset) releases it.
    private var bottomLocked = false
    private var lastScrollY: [String: CGFloat] = [:]
    private var suppressBottomUntil = Date.distantPast

    private func setTopOffset(_ value: CGFloat) {
        guard abs(value - topOffset) >= 0.5 || (value == 0 && topOffset != 0) else { return }
        topOffset = value
        let nearTop = value < 20
        if topState.isAtTop != nearTop { topState.isAtTop = nearTop }
    }

    private func setBottomOffset(_ value: CGFloat) {
        guard abs(value - bottomOffset) >= 0.5 || (value == 0 && bottomOffset != 0) else { return }
        bottomOffset = value
    }

    /// offsetY: 0 at top, grows as the user scrolls down (content moves up).
    func handle(id: String, offsetY: CGFloat) {
        let currentY = offsetY
        let settings = AppSettings.shared

        // 固定模式直接归零，不再跟随滚动偏移
        if !settings.topBarAutoHide && topOffset != 0 {
            setTopOffset(0)
        }
        if !settings.bottomBarAutoHide {
            bottomLocked = false
            if bottomOffset != 0 { setBottomOffset(0) }
        }

        if keyboardUp {
            lastScrollY[id] = currentY
            return
        }
        if currentY <= 0 {
            if topOffset != 0 { setTopOffset(0) }
            lastScrollY[id] = currentY
            return
        }
        if let last = lastScrollY[id] {
            let delta = currentY - last
            // 过滤 0.5pt 以内亚像素抖动；未达阈值不更新 lastScrollY，
            // 小位移可累积到阈值后再一次性应用，不丢滚动量。
            if abs(delta) >= 0.5 {
                if settings.topBarAutoHide {
                    let newTop = min(topHideDistance, max(0, topOffset + delta))
                    setTopOffset(newTop)
                }
                if settings.bottomBarAutoHide && !bottomLocked {
                    let suppressingShrink = delta > 0 && Date() < suppressBottomUntil
                    if !suppressingShrink {
                        let newBottom = min(bottomHideDistance,
                                            max(0, bottomOffset + delta))
                        setBottomOffset(newBottom)
                        if bottomOffset >= bottomHideDistance - 0.5 {
                            bottomOffset = bottomHideDistance
                            bottomLocked = true
                        }
                    }
                }
                lastScrollY[id] = currentY
            }
            return
        }
        lastScrollY[id] = currentY
    }

    /// 切换「固定 / 自动缩回」开关时调用：切到固定立即平滑展开对应栏
    func applyPinSettings() {
        let settings = AppSettings.shared
        if !settings.topBarAutoHide {
            expand()
        }
        if !settings.bottomBarAutoHide {
            expandBottomBar(suppressShrink: false)
        }
    }

    /// Show the TOP bar only (refresh, category switch, ...). This used
    /// to expand both bars; it must not release a locked bottom capsule,
    /// which only a manual capsule tap may expand.
    func expand() {
        guard topOffset != 0 else { return }
        withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) {
            topOffset = 0
            if !topState.isAtTop { topState.isAtTop = true }
        }
    }

    /// Manual capsule tap: the ONLY scroll-independent way to expand the
    /// bottom bar. Releases the latch and suppresses re-shrinking for a
    /// short window so the still-moving list does not immediately
    /// shrink it again; after that, scrolling down shrinks (and
    /// re-latches) it as usual. The top bar is left to the scroll.
    func expandBottomBar(suppressShrink: Bool = true) {
        bottomLocked = false
        if suppressShrink { suppressBottomUntil = Date().addingTimeInterval(1.2) }
        guard bottomOffset != 0 else { return }
        withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) {
            bottomOffset = 0
        }
    }

    /// Tab switch: the new tab's root page starts with both bars shown.
    /// This is not scroll auto-expand; it is the root-page state.
    /// pushedDepth is per-tab state now (tabs stay alive, see
    /// RootView): RootView saves/restores it around the switch via
    /// setPushedDepth, reset() must not zero another tab's count.
    func reset() {
        lastScrollY.removeAll()
        bottomLocked = false
        suppressBottomUntil = .distantPast
        guard topOffset != 0 || bottomOffset != 0 else { return }
        withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) {
            topOffset = 0
            bottomOffset = 0
            if !topState.isAtTop { topState.isAtTop = true }
        }
    }

    func setPushedDepth(_ depth: Int) {
        let clamped = max(0, depth)
        if pushedDepth != clamped { pushedDepth = clamped }
    }

    func pushedPageAppeared() { pushedDepth += 1 }
    // pushedPageDisappeared clamps at 0 (late disappearances).
    func pushedPageDisappeared() { pushedDepth = max(0, pushedDepth - 1) }
}

/// Marks a pushed (non-tab-root) page: while any such page is on screen
/// RootView hides the bottom bar. Apply to the root view of every page
/// reached by navigationDestination / NavigationLink push. Sheets do
/// not need it (they cover the bar themselves).
///
/// Counting: @State counted makes appear/disappear strictly paired per
/// view instance, so push A->B (B appears +1, A disappears -1), pop
/// (A appears +1, B disappears -1), sheet over a pushed page, and tab
/// switches (reset() zeroes, late disappearances clamp at 0) can never
/// leak the count and strand the bar hidden on a tab root page.
struct HideBottomBarModifier: ViewModifier {
    @State private var counted = false
    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !counted else { return }
                counted = true
                ScrollChromeController.shared.pushedPageAppeared()
            }
            .onDisappear {
                guard counted else { return }
                counted = false
                ScrollChromeController.shared.pushedPageDisappeared()
            }
    }
}

struct ScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct ScrollChromeModifier: ViewModifier {
    /// 不用 @ObservedObject：只在滚动回调里调用 handle，
    /// 不因 top/bottomOffset 变化反过来重绘 ScrollView 本身。
    let chrome: ScrollChromeController
    let id: String

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top
            } action: { _, newOffset in
                chrome.handle(id: id, offsetY: newOffset)
            }
        } else {
            content
                .coordinateSpace(name: "chromeScroll-\(id)")
                .onPreferenceChange(ScrollOffsetPreferenceKey.self) { values in
                    if let minY = values[id] {
                        chrome.handle(id: id, offsetY: -minY)
                    }
                }
        }
    }
}


/// 统一私信页（ChatView）同款 40x40 液态玻璃圆形返回按钮：
/// 隐藏系统蓝色 `< 上一页标题` 返回键，并通过 SwipeBackEnabler 保留边缘右滑返回。
/// 仅包裹顶栏的局部监听：滚动时只位移顶栏，不重绘列表。
struct TopChromeOffsetModifier: ViewModifier {
    @ObservedObject var chrome: ScrollChromeController
    func body(content: Content) -> some View {
        let hiddenShift: CGFloat = chrome.topVisibility > 0 ? 0 : 120
        content
            .offset(y: -chrome.topOffset - hiddenShift)
            .allowsHitTesting(chrome.topVisibility > 0)
    }
}

/// 仅包裹首页悬浮按钮的局部监听：滚动时只移动按钮，不重绘列表。
struct FloatingBottomPaddingModifier: ViewModifier {
    @ObservedObject var chrome: ScrollChromeController
    let baseBottom: CGFloat
    func body(content: Content) -> some View {
        content.padding(.bottom, baseBottom - 20 * chrome.bottomProgress)
    }
}

struct GlassBackButtonModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(true)
            .background(SwipeBackEnabler())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)
                    .glassCapsule(radius: 20)
                    .accessibilityLabel("返回")
                }
            }
    }
}

extension View {
    /// Apply to a pushed page's root view to hide the bottom tab bar
    /// while it (or anything pushed above it) is on screen.
    func hidesBottomBar() -> some View {
        modifier(HideBottomBarModifier())
    }

    /// 将系统默认返回键替换为私信页同款液态玻璃圆形返回按钮，并保留侧滑返回。
    func glassBackButton() -> some View {
        modifier(GlassBackButtonModifier())
    }

    /// Apply to a tab's main ScrollView.
    func scrollChrome(_ chrome: ScrollChromeController, id: String) -> some View {
        modifier(ScrollChromeModifier(chrome: chrome, id: id))
    }

    func topChromeOffset(_ chrome: ScrollChromeController) -> some View {
        modifier(TopChromeOffsetModifier(chrome: chrome))
    }

    func floatingBottomChromePadding(_ chrome: ScrollChromeController, base: CGFloat) -> some View {
        modifier(FloatingBottomPaddingModifier(chrome: chrome, baseBottom: base))
    }

    /// iOS 17 fallback probe: overlay on the scroll content stack itself
    /// (not inside the lazy rows, so it is never destroyed while scrolling).
    /// iOS 18+ 已由 onScrollGeometryChange 接管，直接返回 self，
    /// 不再白跑 GeometryReader + PreferenceKey。
    @ViewBuilder
    func scrollChromeTracker(id: String) -> some View {
        if #available(iOS 18.0, *) {
            self
        } else {
        overlay(alignment: .top) {
            Color.clear.frame(height: 1)
                .background(GeometryReader { g in
                    Color.clear.preference(
                        key: ScrollOffsetPreferenceKey.self,
                        value: [id: g.frame(in: .named("chromeScroll-\(id)")).minY])
                })
                .allowsHitTesting(false)
        }
        }
    }
}

// MARK: - Swipe-back (interactive pop) for every pushed page
//
// SwiftUI disables the edge swipe-back gesture when the navigation bar is
// hidden (home does hide it). This bridge scans the window for navigation
// controllers and re-enables interactivePopGestureRecognizer with a
// delegate that only lets it begin when there is a page to pop to, so the
// root page never triggers it and list/category horizontal scrolling is
// untouched (edge pan only, no simultaneous recognition).

import UIKit

final class SwipeBackDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = SwipeBackDelegate()

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let nav = navigationController(for: gestureRecognizer.view) {
            // 转场动画未结束时不触发边缘滑动，防导航栈卡死。
            return nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
        }
        return false
    }

    private func navigationController(for view: UIView?) -> UINavigationController? {
        if let nav = view as? UINavigationController { return nav }
        var responder: UIResponder? = view
        while let r = responder {
            if let nav = r as? UINavigationController { return nav }
            responder = r.next
        }
        return nil
    }
}

/// 挂在任意需要隐藏系统导航栏的页面上：入栈/挂载到 window 时立即
/// 重新启用所属 UINavigationController（及窗口内各栈）的边缘左滑
/// 返回。只挂 RootView 时，消息等独立 NavigationStack 内部 push
/// 隐藏导航栏的详情页不会触发 RootView 更新，手势不会被重新打开。
private final class SwipeBackHostView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.enableSwipeBack()
        }
    }

    func enableSwipeBack() {
        // 1. 优先沿 responder chain 找到当前页面直属的导航控制器
        var responder: UIResponder? = self
        while let r = responder {
            if let nav = r as? UINavigationController,
               let gesture = nav.interactivePopGestureRecognizer {
                gesture.isEnabled = true
                gesture.delegate = SwipeBackDelegate.shared
            }
            responder = r.next
        }
        // 2. 兜底遍历窗口内所有 NavigationController
        guard let window else { return }
        var stack: [UIViewController] = [window.rootViewController].compactMap { $0 }
        while let vc = stack.popLast() {
            if let nav = vc as? UINavigationController,
               let gesture = nav.interactivePopGestureRecognizer {
                gesture.isEnabled = true
                gesture.delegate = SwipeBackDelegate.shared
            }
            stack.append(contentsOf: vc.children)
            if let presented = vc.presentedViewController { stack.append(presented) }
        }
    }
}

struct SwipeBackEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = SwipeBackHostView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            (uiView as? SwipeBackHostView)?.enableSwipeBack()
        }
    }
}

// MARK: - Chrome glass capsule (top category bar + bottom tab bar)
//
// Material ported 1:1 from zhihu-minus-minus (huamurui/zhihu-minus-minus,
// GPL-3.0; see NOTICE.md):
// - src/components/surfaces/FloatingSurface.tsx: liquid glass is active
//   only when the iOS 26 glass API exists AND Reduce Transparency is
//   off (useIsLiquidGlassActive / isLiquidGlassSupported); the glass
//   itself is the system GlassView with glassEffectStyle "regular"
//   (default), isInteractive false unless a button asks for it.
//   Deviation: a soft cool-grey tint is applied by default (zhihu
//   uses none) so the capsules read against a pure-white page;
//   1.1.25 makes style/tint/alpha/border user-customizable in
//   Settings (defaults = the 1.1.24 cool-grey values).
// - src/components/home/GlassTopNavigation.tsx: the top track is that
//   regular GlassView as an absolute-fill layer BEHIND the tabs
//   (pointerEvents none), colorScheme forced light/dark, inside a
//   wrapper with borderRadius = half the height (24/48) and
//   overflow hidden; border is StyleSheet.hairlineWidth in
//   contentBorder (= textSecondary at 0.16 alpha, constants/theme.ts).
//   No shadow, no fill, no gradient sheen anywhere.
// - src/app/(tabs)/_layout.ios.tsx: the iOS bottom bar is the system
//   NativeTabs bar (minimizeBehavior onScrollDown on iOS 26+), i.e.
//   the same system regular glass; our five-tab capsule keeps its own
//   shrink/manual-expand rules, so it uses the same GlassView regular
//   material as the top track instead of the native tab bar.
// - Fallback when glass is unavailable (FloatingSurface BlurView /
//   GlassTopNavigation + src/app/(tabs)/index.tsx custom bottom bar):
//   BlurView intensity 100 (top) / 130 (bottom), tint light/dark, over
//   rgba(255,255,255,0.85) light / rgba(0,0,0,0.7) dark, same hairline
//   border, same radius (bottom 32/64). Mapped below to
//   systemThinMaterial (100) / systemMaterial (130) with the
//   customizable cool-grey tint (1.1.24/1.1.25) for contrast.
//
// Why the bars read as solid white before: they used CommonViews'
// glassCapsule, which wrapped the glass in a SwiftUI .clipShape mask,
// a white-gradient stroke (0.75 white at the top) and a .shadow, and
// the top bar additionally carried .opacity(topVisibility). Zhihu's
// glass-mode top style (topGlassNavAnimStyle in (tabs)/index.tsx)
// deliberately hides by translateY only, with the comment that
// intermediate opacity destroys the native glass refraction context;
// alpha/mask/shadow grouping around a UIVisualEffectView likewise
// breaks its backdrop sampling and flattens regular glass to a white
// plate on a white page. This modifier therefore adds NOTHING around
// the glass except the zhihu wrapper clip (cornerRadius +
// clipsToBounds on the background container only, content above it
// unmasked) and the hairline border. No opacity, no shadow, no fill.
struct ChromeGlassBackground: UIViewRepresentable {
    var cornerRadius: CGFloat
    var fallbackIntensity: CGFloat
    var dark: Bool
    var reduceTransparency: Bool
    var style: ChromeGlassStyle
    var tintBaseColor: UIColor
    var tintAlpha: CGFloat
    /// 按压透镜用交互式液态玻璃（iOS 26 isInteractive）
    var interactive: Bool = false

    final class Coordinator {
        var structureKey = ""
        var effectView: UIVisualEffectView?
        var solidView: UIView?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    private var liquidGlassAvailable: Bool {
        !reduceTransparency
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
            && NSClassFromString("UIGlassEffect") != nil
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        configure(container, context: context)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        configure(container, context: context)
    }

    private func configure(_ container: UIView, context: Context) {
        container.layer.cornerRadius = cornerRadius
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true

        let clampedAlpha = min(max(tintAlpha, 0), 0.95)
        let useLiquid = style.isLiquid && liquidGlassAvailable
        // 1.7 新增液态变体的着色（液态与降级毛玻璃共用同一套）：
        // 烟熏固定深灰半透、柔雾雾面底、晶透/炫彩边低着色突出镜面边。
        let effectiveTint: UIColor?
        switch style {
        case .liquidDarkSmoke:
            effectiveTint = UIColor(red: 0.10, green: 0.11, blue: 0.13,
                                    alpha: max(clampedAlpha, 0.42))
        case .liquidFrosted:
            let fogBase = dark ? UIColor(white: 0.18, alpha: 1) : UIColor.white
            effectiveTint = fogBase.withAlphaComponent(max(clampedAlpha, 0.48))
        case .liquidCrystal, .liquidPrismatic:
            effectiveTint = clampedAlpha <= 0.01
                ? nil : tintBaseColor.withAlphaComponent(clampedAlpha * 0.45)
        default:
            effectiveTint = clampedAlpha <= 0.01
                ? nil : tintBaseColor.withAlphaComponent(clampedAlpha)
        }
        let structureKey = "\(style.rawValue)|\(useLiquid)|\(dark)|\(fallbackIntensity)|\(reduceTransparency)"

        // 1. 纯色半透明模式（无模糊）
        if style == .solidTint || reduceTransparency {
            if context.coordinator.structureKey != structureKey {
                context.coordinator.structureKey = structureKey
                context.coordinator.effectView?.removeFromSuperview()
                context.coordinator.effectView = nil
                context.coordinator.solidView?.removeFromSuperview()

                let solid = UIView()
                solid.isUserInteractionEnabled = false
                solid.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(solid)
                NSLayoutConstraint.activate([
                    solid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    solid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    solid.topAnchor.constraint(equalTo: container.topAnchor),
                    solid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                ])
                context.coordinator.solidView = solid
            }
            // 纯色模式下默认略微提高不透明度，避免过淡看不清文字
            let solidAlpha = reduceTransparency ? max(clampedAlpha, 0.88) : clampedAlpha
            context.coordinator.solidView?.backgroundColor = tintBaseColor.withAlphaComponent(solidAlpha)
            return
        }

        // 2. 液态玻璃（iOS 26+）或 经典毛玻璃（全系统 / iOS 17–18 降级）
        context.coordinator.solidView?.removeFromSuperview()
        context.coordinator.solidView = nil

        if useLiquid, let glassClass = NSClassFromString("UIGlassEffect") as? UIVisualEffect.Type {
            // 液态玻璃：tintColor 变化需重新赋 effect，原地更新无须拆装约束
            let effect = glassClass.init()
            if effect.responds(to: Selector(("setStyle:"))) {
                // 0 = UIGlassEffectStyleRegular, 1 = UIGlassEffectStyleClear
                // 晶透/炫彩边走 clear 突出镜面高光与折射边
                let useClearCode = (style == .liquidClear
                    || style == .liquidCrystal || style == .liquidPrismatic)
                effect.setValue(useClearCode ? 1 : 0, forKey: "style")
            }
            if effect.responds(to: Selector(("setTintColor:"))) {
                effect.setValue(effectiveTint, forKey: "tintColor")
            }
            if effect.responds(to: Selector(("setIsInteractive:"))) {
                effect.setValue(interactive, forKey: "isInteractive")
            } else if effect.responds(to: Selector(("setInteractive:"))) {
                effect.setValue(interactive, forKey: "interactive")
            }

            if let existing = context.coordinator.effectView,
               context.coordinator.structureKey == structureKey {
                existing.effect = effect
                existing.overrideUserInterfaceStyle = dark ? .dark : .light
            } else {
                context.coordinator.structureKey = structureKey
                context.coordinator.effectView?.removeFromSuperview()
                let ev = UIVisualEffectView(effect: effect)
                ev.backgroundColor = .clear
                ev.contentView.backgroundColor = .clear
                ev.isUserInteractionEnabled = false
                ev.overrideUserInterfaceStyle = dark ? .dark : .light
                ev.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(ev)
                NSLayoutConstraint.activate([
                    ev.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    ev.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    ev.topAnchor.constraint(equalTo: container.topAnchor),
                    ev.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                ])
                context.coordinator.effectView = ev
            }
        } else {
            // 经典毛玻璃 / iOS 17–18 降级路径
            let blurStyle: UIBlurEffect.Style
            switch style {
            case .liquidClear, .liquidCrystal, .liquidPrismatic:
                blurStyle = .systemUltraThinMaterial
            case .liquidFrosted, .liquidDarkSmoke:
                blurStyle = .systemMaterial
            default:
                blurStyle = fallbackIntensity >= 130 ? .systemMaterial : .systemThinMaterial
            }

            if context.coordinator.structureKey != structureKey || context.coordinator.effectView == nil {
                context.coordinator.structureKey = structureKey
                context.coordinator.effectView?.removeFromSuperview()
                let ev = UIVisualEffectView(effect: UIBlurEffect(style: blurStyle))
                ev.backgroundColor = .clear
                ev.isUserInteractionEnabled = false
                ev.overrideUserInterfaceStyle = dark ? .dark : .light
                ev.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(ev)
                NSLayoutConstraint.activate([
                    ev.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                    ev.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                    ev.topAnchor.constraint(equalTo: container.topAnchor),
                    ev.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                ])
                context.coordinator.effectView = ev
            }
            context.coordinator.effectView?.overrideUserInterfaceStyle = dark ? .dark : .light
            context.coordinator.effectView?.contentView.backgroundColor = effectiveTint
        }
    }
}

struct ChromeGlassCapsuleModifier: ViewModifier {
    var radius: CGFloat
    var fallbackIntensity: CGFloat
    var slot: ChromeBarSlot = .top
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @EnvironmentObject private var settings: AppSettings

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let borderOpacity = min(max(settings.chromeBorderAlpha, 0), 0.28)
        let activeStyle = settings.glassStyle(for: slot)
        content
            .background(ChromeGlassBackground(
                cornerRadius: radius,
                fallbackIntensity: fallbackIntensity,
                dark: dark,
                reduceTransparency: reduceTransparency,
                style: activeStyle,
                tintBaseColor: settings.resolvedChromeTintBaseColor(dark: dark),
                tintAlpha: CGFloat(settings.chromeTintAlpha)))
            .overlay { styleBorder(style: activeStyle, dark: dark,
                                   borderOpacity: borderOpacity) }
            // 晶透轻投影（阴影加在内容层而非玻璃采样层，不破坏折射）
            .shadow(color: activeStyle == .liquidCrystal
                        ? Color.black.opacity(dark ? 0.28 : 0.10) : Color.clear,
                    radius: activeStyle == .liquidCrystal ? 8 : 0,
                    y: activeStyle == .liquidCrystal ? 2 : 0)
    }

    /// 晶透亮白镜面边 / 炫彩边棱镜渐变边 / 其余样式沿用描边强度设置
    @ViewBuilder
    private func styleBorder(style: ChromeGlassStyle, dark: Bool,
                             borderOpacity: Double) -> some View {
        if style == .liquidCrystal {
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(dark ? 0.50 : 0.92),
                            Color.white.opacity(dark ? 0.14 : 0.35),
                            Color.black.opacity(dark ? 0.25 : 0.08)
                        ],
                        startPoint: .top, endPoint: .bottom),
                    lineWidth: 1.0)
                .allowsHitTesting(false)
        } else if style == .liquidPrismatic {
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(dark ? 0.55 : 0.95),
                            Color.cyan.opacity(0.32),
                            Color.purple.opacity(0.28),
                            Color.white.opacity(dark ? 0.35 : 0.80)
                        ],
                        startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1.1)
                .allowsHitTesting(false)
        } else {
            Capsule()
                .strokeBorder(
                    dark
                        ? Color.white.opacity(borderOpacity * 1.4)
                        : Color.black.opacity(borderOpacity),
                    lineWidth: borderOpacity > 0.005 ? 0.5 : 0)
                .allowsHitTesting(false)
        }
    }
}

extension View {
    /// Top category capsule / bottom five-tab capsule material,
    /// zhihu-minus-minus regular liquid glass (see above). Not for
    /// detail-page buttons, which keep glassCapsule.
    func chromeGlassCapsule(radius: CGFloat,
                            fallbackIntensity: CGFloat,
                            slot: ChromeBarSlot = .top) -> some View {
        modifier(ChromeGlassCapsuleModifier(radius: radius,
                                            fallbackIntensity: fallbackIntensity,
                                            slot: slot))
    }
}


// MARK: - 隐藏系统 UIRefreshControl 菊花（避免透过半透明悬浮顶栏出现双重转圈）
// 保留 SwiftUI 原生 .refreshable 的下拉触发手势与回弹手感，只把挂在
// UIScrollView 顶部（恰好被半透明顶栏盖住）的系统 UIRefreshControl
// 设为透明不可见，刷新状态只展示顶栏下方的自定义「正在刷新…」。
private final class RefreshControlHiderView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        hide()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        hide()
    }
    func hide() {
        DispatchQueue.main.async { [weak self] in
            var v: UIView? = self?.superview
            while let cur = v {
                if let scroll = cur as? UIScrollView, let rc = scroll.refreshControl {
                    rc.tintColor = .clear
                    rc.alpha = 0
                    return
                }
                v = cur.superview
            }
        }
    }
}

private struct HideSystemRefreshControl: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = RefreshControlHiderView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? RefreshControlHiderView)?.hide()
    }
}

extension View {
    /// 保留 .refreshable 下拉手势，但隐藏位于 y=0 的系统菊花，
    /// 配合自定义刷新指示条使用（首页/详情页顶栏下方「正在刷新…」）。
    func hideSystemRefreshIndicator() -> some View {
        background(HideSystemRefreshControl())
    }
}

// MARK: - 修复 TabView(.page) 底部安全区空白遮挡
// TabView(.tabViewStyle(.page)) 底层为 UICollectionView（PagingCollectionView），
// 即使外层应用了 .ignoresSafeArea(.container, edges: .bottom)，UIKit 仍会为其自动
// 附加 bottom adjustedContentInset（全面屏 34pt），导致每个分页 Cell 与内部 ScrollView
// 高度被裁短 34pt，首页底部出现一小块空白遮挡列表。将所属分页 UICollectionView 的
// contentInsetAdjustmentBehavior 设为 .never 并刷新布局，即可让列表完整延伸至底边。
private final class PagingBottomInsetFixView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        fix()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        fix()
    }
    func fix() {
        DispatchQueue.main.async { [weak self] in
            var v: UIView? = self?.superview
            while let cur = v {
                if let cv = cur as? UICollectionView {
                    if cv.contentInsetAdjustmentBehavior != .never {
                        cv.contentInsetAdjustmentBehavior = .never
                        cv.collectionViewLayout.invalidateLayout()
                        cv.setNeedsLayout()
                    }
                    return
                }
                v = cur.superview
            }
        }
    }
}

private struct DisablePagingCollectionSafeAreaInset: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = PagingBottomInsetFixView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        (uiView as? PagingBottomInsetFixView)?.fix()
    }
}

extension View {
    /// 消除 TabView(.page) 底层 UICollectionView 自动附加的底部安全区内边距，
    /// 让分页内的 ScrollView 完整延伸到屏幕底边，避免底部出现空白遮挡。
    func ignorePagingBottomSafeAreaInset() -> some View {
        background(DisablePagingCollectionSafeAreaInset())
    }
}

// MARK: - 页面背景底色（1.5 自定义：预设/取色，空 = 随系统）
struct AppPageBackgroundModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var settings: AppSettings

    func body(content: Content) -> some View {
        content
            .background(
                settings.resolvedPageBackground(dark: scheme == .dark)
                    .ignoresSafeArea()
            )
    }
}

extension View {
    /// 应用用户自定义的页面背景底色（未设置时自动回退为系统 systemBackground）。
    func appPageBackground() -> some View {
        modifier(AppPageBackgroundModifier())
    }
}

// MARK: - 底栏按压液态放大透镜（1.7）

/// 底栏按住/拖动扫选时的 iOS 26 风格高透液态玻璃透镜：
/// clear 交互式液态玻璃 + 亮白镜面边 + 淡青紫棱镜边 + 轻阴影。
/// iOS 17–18 自动降级超薄毛玻璃（ChromeGlassBackground 内处理）。
struct TabPressedGlassLens: View {
    var radius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let dark = scheme == .dark
        ChromeGlassBackground(
            cornerRadius: radius,
            fallbackIntensity: 100,
            dark: dark,
            reduceTransparency: reduceTransparency,
            style: .liquidClear,
            tintBaseColor: dark ? UIColor(white: 0.22, alpha: 1) : .white,
            tintAlpha: dark ? 0.16 : 0.12,
            interactive: true
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(dark ? 0.65 : 0.98),
                            Color.cyan.opacity(0.28),
                            Color.purple.opacity(0.24),
                            Color.white.opacity(dark ? 0.45 : 0.88)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.25
                )
        )
        .shadow(color: Color.black.opacity(dark ? 0.32 : 0.12), radius: 10, y: 3)
        .allowsHitTesting(false)
    }
}
