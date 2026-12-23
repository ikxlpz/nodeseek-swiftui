import SwiftUI
import UIKit
import UserNotifications
import BackgroundTasks

/// 顶栏与底栏玻璃材质样式
enum ChromeGlassStyle: String, CaseIterable, Identifiable {
    case liquidRegular   = "liquid_regular"   // iOS 26 液态玻璃（常规）
    case liquidClear     = "liquid_clear"     // iOS 26 液态玻璃（通透）
    case liquidCrystal   = "liquid_crystal"   // 液态晶透高光（亮白镜面边 + 轻投影）
    case liquidFrosted   = "liquid_frosted"   // 液态柔雾（高可读性柔光雾层）
    case liquidPrismatic = "liquid_prismatic" // 液态炫彩边（青蓝/淡紫棱镜高光边）
    case liquidDarkSmoke = "liquid_smoke"     // 液态烟熏（深灰半透悬浮感）
    case frostedBlur     = "frosted_blur"     // 经典毛玻璃（全系统统一）
    case solidTint       = "solid_tint"       // 纯色半透明（无模糊）

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liquidRegular:   return "液态常规"
        case .liquidClear:     return "液态通透"
        case .liquidCrystal:   return "液态晶透"
        case .liquidFrosted:   return "液态柔雾"
        case .liquidPrismatic: return "液态炫彩边"
        case .liquidDarkSmoke: return "液态烟熏"
        case .frostedBlur:     return "经典毛玻璃"
        case .solidTint:       return "纯色半透明"
        }
    }

    var subtitle: String {
        switch self {
        case .liquidRegular:   return "系统标准液态玻璃"
        case .liquidClear:     return "清透折射，低遮挡"
        case .liquidCrystal:   return "亮白镜面高光 + 轻投影"
        case .liquidFrosted:   return "柔光雾感，文字更清晰"
        case .liquidPrismatic: return "青蓝淡紫棱镜边缘折射"
        case .liquidDarkSmoke: return "深邃烟熏玻璃质感"
        case .frostedBlur:     return "经典高斯模糊材质"
        case .solidTint:       return "关闭模糊，纯半透明底"
        }
    }

    var icon: String {
        switch self {
        case .liquidRegular:   return "drop.fill"
        case .liquidClear:     return "sparkles"
        case .liquidCrystal:   return "diamond.fill"
        case .liquidFrosted:   return "cloud.fill"
        case .liquidPrismatic: return "rainbow"
        case .liquidDarkSmoke: return "moon.haze.fill"
        case .frostedBlur:     return "aqi.medium"
        case .solidTint:       return "circle.lefthalf.filled"
        }
    }

    /// 是否液态玻璃家族（iOS 26 UIGlassEffect；iOS 17–18 降级毛玻璃）
    var isLiquid: Bool {
        switch self {
        case .liquidRegular, .liquidClear, .liquidCrystal,
             .liquidFrosted, .liquidPrismatic, .liquidDarkSmoke:
            return true
        case .frostedBlur, .solidTint:
            return false
        }
    }
}

/// 帖子/评论长图展示方式（1.2，sry 文档）
enum LongImageMode: String, CaseIterable {
    case square // 方形截顶 + 渐变遮罩（默认）
    case thumb  // 缩略小图
    case full   // 原图直出
}

/// 顶栏/底栏槽位（1.5 样式拆分：顶/底各自独立设置）
enum ChromeBarSlot {
    case top
    case bottom
}

/// 顶栏/底栏预设颜色（hex 为空代表自动冷灰，随日夜模式切换）
struct ChromeColorPreset: Identifiable {
    let id: String
    let name: String
    let hex: String          // "" 表示自动冷灰
    let previewColor: Color
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    @AppStorage("set.appearance") var appearance = "system"      // system/light/dark
    @AppStorage("set.accent") var accentIndex = 0
    @AppStorage("set.font") var fontName = "system"             // system/rounded/serif/mono
    @AppStorage("set.fontSize") var fontSize = 1                // 旧版档位 0小 1中 2大 3特大（自动迁移用）
    /// 全局字体自由缩放比例（0.85–1.35，1.0 为默认 16pt 基准）
    @AppStorage("set.fontScale") var fontScale = 1.0
    /// 帖子列表布局大小（1.1.17 起取代旧「紧凑布局」开关）：
    /// 滑杆连续调节 0.8–1.25，1.0 为默认。旧开关值在 init 迁移。
    @AppStorage("set.layoutScale") var layoutScale = 1.0
    @AppStorage("set.commentMode") var commentMode = "scroll"   // scroll/page
    /// 帖子与评论内的竖向长图展示方式：square / thumb / full
    @AppStorage("set.longImageMode") var longImageMode = LongImageMode.square.rawValue
    @AppStorage("set.autoExpand.v2") var autoExpand = true   // 楼中楼默认展开（照 Seekly 视频），设置里可关
    @AppStorage("set.showSignature") var showSignature = true
    @AppStorage("set.translate") var translateEnabled = false
    /// 外链打开方式：inApp = 内置 Safari（默认），system = 系统浏览器
    @AppStorage("set.linkOpenMode") var linkOpenMode = "inApp"

    var openLinksInAppBrowser: Bool {
        linkOpenMode != "system"
    }
    @AppStorage("set.language") var language = "system"         // system/zh-Hans/zh-Hant/en
    @AppStorage("set.dnd") var dnd = false
    @AppStorage("set.autoCheckIn") var autoCheckIn = true
    @AppStorage("set.notifyKeyword") var notifyKeyword = false
    @AppStorage("set.notifyInbox") var notifyInbox = false
    @AppStorage("set.keywords") var keywordsText = ""

    // MARK: - 关键词屏蔽帖子（与通知关键词 set.keywords 独立）
    @AppStorage("set.blockedKeywordsEnabled") var blockedKeywordsEnabled = true
    @AppStorage("set.blockedKeywordsRaw") var blockedKeywordsRaw = ""
    @AppStorage("set.blockedKeywordsIncludePinned") var blockedKeywordsIncludePinned = false
    @AppStorage("set.blockedKeywordsIncludeSearch") var blockedKeywordsIncludeSearch = true

    // 按 raw 键失效的内存缓存：列表每帧重绘不再反复 split。
    private var _cachedBlockedKeywordsRaw: String?
    private var _cachedBlockedKeywords: [String] = []

    /// 已生效的屏蔽关键词数组（按换行存储，去空、大小写无关去重）
    var blockedKeywords: [String] {
        if _cachedBlockedKeywordsRaw == blockedKeywordsRaw {
            return _cachedBlockedKeywords
        }
        var seen = Set<String>()
        let parsed = blockedKeywordsRaw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        _cachedBlockedKeywordsRaw = blockedKeywordsRaw
        _cachedBlockedKeywords = parsed
        return parsed
    }

    /// 添加一个或多个关键词（支持换行、英文/中文逗号、顿号分隔），自动大小写无关去重
    @discardableResult
    func addBlockedKeywords(from input: String) -> Int {
        let separators = CharacterSet(charactersIn: ",，、\n\r")
        let incoming = input
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !incoming.isEmpty else { return 0 }
        var list = blockedKeywords
        var existingLower = Set(list.map { $0.lowercased() })
        var added = 0
        for kw in incoming {
            let key = kw.lowercased()
            if existingLower.insert(key).inserted {
                list.append(kw)
                added += 1
            }
        }
        if added > 0 {
            blockedKeywordsRaw = list.joined(separator: "\n")
        }
        return added
    }

    /// 删除指定关键词
    func removeBlockedKeyword(_ keyword: String) {
        let list = blockedKeywords.filter { $0 != keyword }
        blockedKeywordsRaw = list.joined(separator: "\n")
    }

    /// 按索引批量删除（供 SwiftUI List `.onDelete` 使用）
    func removeBlockedKeywords(at offsets: IndexSet) {
        var list = blockedKeywords
        list.remove(atOffsets: offsets)
        blockedKeywordsRaw = list.joined(separator: "\n")
    }

    /// 清空全部屏蔽关键词
    func clearBlockedKeywords() {
        blockedKeywordsRaw = ""
    }

    /// 判断帖子是否命中关键词屏蔽（不区分大小写匹配标题）
    /// 批量过滤时先取一次 let kws = blockedKeywords 传入，
    /// 避免循环内重复判定。
    func isPostBlocked(_ post: PostSummary, isPinned: Bool = false,
                       cachedKeywords: [String]? = nil) -> Bool {
        guard blockedKeywordsEnabled else { return false }
        if isPinned && !blockedKeywordsIncludePinned { return false }
        let keywords = cachedKeywords ?? blockedKeywords
        guard !keywords.isEmpty else { return false }
        return keywords.contains { kw in
            post.title.localizedCaseInsensitiveContains(kw)
        }
    }
    @AppStorage("set.sort") var sortRaw = SortMode.newPost.rawValue

    // MARK: 首页板块排序与隐藏
    /// 逗号分隔的 Category.rawValue 顺序；空字符串表示默认顺序
    @AppStorage("set.categoryOrder") var categoryOrderRaw = ""
    /// 逗号分隔的已隐藏 Category.rawValue（「全部」不可隐藏）
    @AppStorage("set.hiddenCategories") var hiddenCategoriesRaw = ""

    // 板块顺序/隐藏/可见列表缓存，raw 未变 O(1) 返回。
    private var _cachedCatOrderRaw: String?
    private var _cachedCatHiddenRaw: String?
    private var _cachedOrderedCategories: [Category] = []
    private var _cachedHiddenCategorySet: Set<Category> = []
    private var _cachedVisibleCategories: [Category] = []

    private func refreshCategoryCacheIfNeeded() {
        guard _cachedCatOrderRaw != categoryOrderRaw
                || _cachedCatHiddenRaw != hiddenCategoriesRaw else { return }
        let saved = categoryOrderRaw
            .split(separator: ",")
            .compactMap { Category(rawValue: String($0)) }
        var seen = Set<Category>()
        var ordered: [Category] = []
        for c in saved where seen.insert(c).inserted { ordered.append(c) }
        for c in Category.allCases where seen.insert(c).inserted { ordered.append(c) }
        let hidden = Set(
            hiddenCategoriesRaw
                .split(separator: ",")
                .compactMap { Category(rawValue: String($0)) }
                .filter { $0 != .all } // 「全部」强制保留可见
        )
        let visible = ordered.filter { !hidden.contains($0) }
        _cachedCatOrderRaw = categoryOrderRaw
        _cachedCatHiddenRaw = hiddenCategoriesRaw
        _cachedOrderedCategories = ordered
        _cachedHiddenCategorySet = hidden
        _cachedVisibleCategories = visible.isEmpty ? [.all] : visible
    }

    /// 按用户自定义顺序排列的全部板块（兼容未来新增枚举项）
    var orderedCategories: [Category] {
        refreshCategoryCacheIfNeeded()
        return _cachedOrderedCategories
    }

    var hiddenCategorySet: Set<Category> {
        refreshCategoryCacheIfNeeded()
        return _cachedHiddenCategorySet
    }

    /// 首页顶栏实际展示的板块列表（保证至少保留「全部」）
    var visibleCategories: [Category] {
        refreshCategoryCacheIfNeeded()
        return _cachedVisibleCategories
    }

    func saveCategoryOrder(_ list: [Category]) {
        categoryOrderRaw = list.map(\.rawValue).joined(separator: ",")
    }

    func setCategory(_ c: Category, hidden: Bool) {
        guard c != .all else { return }
        var set = hiddenCategorySet
        if hidden { set.insert(c) } else { set.remove(c) }
        hiddenCategoriesRaw = set.map(\.rawValue).joined(separator: ",")
    }

    func resetCategories() {
        categoryOrderRaw = ""
        hiddenCategoriesRaw = ""
    }

    // MARK: 首页悬浮按钮显示控制
    @AppStorage("set.fab.showRefresh") var showRefreshButton = true
    @AppStorage("set.fab.showSort") var showSortButton = true
    @AppStorage("set.fab.showNewPost") var showNewPostButton = true

    // MARK: 顶栏与底栏外观 & 缩回/固定
    /// 玻璃样式：liquid_regular / liquid_clear / frosted_blur / solid_tint
    /// 旧统一玻璃样式（保留用于升级迁移兜底）
    @AppStorage("set.chrome.style") var chromeGlassStyleRaw = ChromeGlassStyle.liquidRegular.rawValue
    /// 顶栏独立玻璃样式（空字符串时回退到 chromeGlassStyleRaw）
    @AppStorage("set.chrome.topStyle") var topChromeGlassStyleRaw = ""
    /// 底栏独立玻璃样式（空字符串时回退到 chromeGlassStyleRaw）
    @AppStorage("set.chrome.bottomStyle") var bottomChromeGlassStyleRaw = ""
    /// 页面背景底色 Hex（空字符串 = 跟随系统 systemBackground）
    @AppStorage("set.pageBgHex") var pageBackgroundHex = ""
    /// 顶栏/底栏着色 Hex（空字符串 = 自动冷灰，浅色 #E3E3E8 / 深色 #29292E）
    @AppStorage("set.chrome.tintHex") var chromeTintHex = ""
    /// 顶栏/底栏着色不透明度（0.0 ~ 0.95，默认 0.58）
    @AppStorage("set.chrome.tintAlpha") var chromeTintAlpha = 0.58
    /// 顶栏/底栏胶囊描边不透明度（0.0 ~ 0.28，默认 0.10）
    @AppStorage("set.chrome.borderAlpha") var chromeBorderAlpha = 0.10
    /// 顶栏滚动自动缩回（true = 滚动隐藏，false = 始终固定）
    @AppStorage("set.chrome.topAutoHide") var topBarAutoHide = true
    /// 底栏滚动自动缩回（true = 滚动缩成胶囊，false = 始终固定展开）
    @AppStorage("set.chrome.bottomAutoHide") var bottomBarAutoHide = true
    /// 顶栏玻璃胶囊高度（上下宽度，36 ~ 60pt，默认 46pt = 当前高度）
    @AppStorage("set.chrome.topBarHeight") var topBarHeight = 46.0
    /// 底栏玻璃胶囊高度（上下宽度，52 ~ 80pt，默认 64pt = 当前高度）
    @AppStorage("set.chrome.bottomBarHeight") var bottomBarHeight = 64.0

    var topBarH: CGFloat { CGFloat(min(max(topBarHeight, 36), 60)) }
    var bottomBarH: CGFloat { CGFloat(min(max(bottomBarHeight, 52), 80)) }

    /// 设备底部安全区（全面屏 34，非全面屏 0）。
    static var deviceSafeBottom: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })?
            .safeAreaInsets.bottom ?? 0
    }
    /// 底栏距物理底边留白（1.1 贴底优化）：全面屏固定 21
    ///（小白条顶边 13 + 8 间距），非全面屏 12。
    static var bottomBarBottomInset: CGFloat {
        deviceSafeBottom > 0 ? 21 : 12
    }
    /// 底栏相对旧位置（安全区内 +10）的下移量：全面屏 23，
    /// 非全面屏 -2。列表底部留白/悬浮按钮/toast 按此同步，
    /// 与底栏相对间距保持不变、最后一行不被遮挡。
    static var bottomBarDownShift: CGFloat {
        (deviceSafeBottom + 10) - bottomBarBottomInset
    }

    static let chromeColorPresets: [ChromeColorPreset] = [
        ChromeColorPreset(id: "auto",   name: "自动冷灰", hex: "",        previewColor: Color(red: 0.89, green: 0.89, blue: 0.91)),
        ChromeColorPreset(id: "white",  name: "纯白",     hex: "#FFFFFF", previewColor: .white),
        ChromeColorPreset(id: "ice",    name: "浅蓝灰",   hex: "#DDE7F2", previewColor: Color(red: 0.867, green: 0.906, blue: 0.949)),
        ChromeColorPreset(id: "warm",   name: "暖米灰",   hex: "#EFECE6", previewColor: Color(red: 0.937, green: 0.925, blue: 0.902)),
        ChromeColorPreset(id: "sage",   name: "淡雾绿",   hex: "#E2ECE7", previewColor: Color(red: 0.886, green: 0.925, blue: 0.906)),
        ChromeColorPreset(id: "lilac",  name: "淡紫灰",   hex: "#EAE7F2", previewColor: Color(red: 0.918, green: 0.906, blue: 0.949)),
        ChromeColorPreset(id: "slate",  name: "深炭灰",   hex: "#29292E", previewColor: Color(red: 0.161, green: 0.161, blue: 0.180)),
    ]

    var chromeGlassStyle: ChromeGlassStyle {
        get { ChromeGlassStyle(rawValue: chromeGlassStyleRaw) ?? .liquidRegular }
        set { chromeGlassStyleRaw = newValue.rawValue }
    }

    var topChromeGlassStyle: ChromeGlassStyle {
        get {
            let raw = topChromeGlassStyleRaw.isEmpty ? chromeGlassStyleRaw : topChromeGlassStyleRaw
            return ChromeGlassStyle(rawValue: raw) ?? .liquidRegular
        }
        set { topChromeGlassStyleRaw = newValue.rawValue }
    }

    var bottomChromeGlassStyle: ChromeGlassStyle {
        get {
            let raw = bottomChromeGlassStyleRaw.isEmpty ? chromeGlassStyleRaw : bottomChromeGlassStyleRaw
            return ChromeGlassStyle(rawValue: raw) ?? .liquidRegular
        }
        set { bottomChromeGlassStyleRaw = newValue.rawValue }
    }

    func glassStyle(for slot: ChromeBarSlot) -> ChromeGlassStyle {
        slot == .top ? topChromeGlassStyle : bottomChromeGlassStyle
    }

    // MARK: 页面背景底色自定义
    static let pageBgPresets: [ChromeColorPreset] = [
        // 浅色与护眼系
        ChromeColorPreset(id: "system",   name: "随系统",   hex: "",        previewColor: Color(.systemBackground)),
        ChromeColorPreset(id: "white",    name: "纯白",     hex: "#FFFFFF", previewColor: .white),
        ChromeColorPreset(id: "softwhite", name: "柔和白",   hex: "#F5F4F0", previewColor: Color(red: 0.961, green: 0.957, blue: 0.941)),
        ChromeColorPreset(id: "mist",     name: "浅雾灰",   hex: "#F2F3F5", previewColor: Color(red: 0.949, green: 0.953, blue: 0.961)),
        ChromeColorPreset(id: "iosgray",  name: "苹果浅灰", hex: "#F2F2F7", previewColor: Color(red: 0.949, green: 0.949, blue: 0.969)),
        ChromeColorPreset(id: "paper",    name: "护眼米纸", hex: "#F6F1E7", previewColor: Color(red: 0.965, green: 0.945, blue: 0.906)),
        ChromeColorPreset(id: "parchment",name: "羊皮暖黄", hex: "#F4ECD8", previewColor: Color(red: 0.957, green: 0.925, blue: 0.847)),
        ChromeColorPreset(id: "ice",      name: "浅冰蓝",   hex: "#EEF4FA", previewColor: Color(red: 0.933, green: 0.957, blue: 0.980)),
        ChromeColorPreset(id: "sky",      name: "晴空淡蓝", hex: "#E8F1FB", previewColor: Color(red: 0.910, green: 0.945, blue: 0.984)),
        ChromeColorPreset(id: "sage",     name: "淡豆沙绿", hex: "#EDF4EE", previewColor: Color(red: 0.929, green: 0.957, blue: 0.933)),
        ChromeColorPreset(id: "mint",     name: "薄荷轻绿", hex: "#E6F4EE", previewColor: Color(red: 0.902, green: 0.957, blue: 0.933)),
        ChromeColorPreset(id: "sakura",   name: "樱花淡粉", hex: "#FBF0F3", previewColor: Color(red: 0.984, green: 0.941, blue: 0.953)),
        ChromeColorPreset(id: "lavender", name: "熏衣草紫", hex: "#F2EFF9", previewColor: Color(red: 0.949, green: 0.937, blue: 0.976)),
        // 深色与暗夜系
        ChromeColorPreset(id: "night",    name: "暗夜深灰", hex: "#16171A", previewColor: Color(red: 0.086, green: 0.090, blue: 0.102)),
        ChromeColorPreset(id: "charcoal", name: "炭黑墨灰", hex: "#1C1C1E", previewColor: Color(red: 0.110, green: 0.110, blue: 0.118)),
        ChromeColorPreset(id: "midnight", name: "午夜深蓝", hex: "#111827", previewColor: Color(red: 0.067, green: 0.094, blue: 0.153)),
        ChromeColorPreset(id: "oled",     name: "纯黑",     hex: "#000000", previewColor: .black),
    ]

    /// 是否设置了自定义页面背景（空 = 随系统，各页保留原有默认底）
    var hasCustomPageBackground: Bool {
        UIColor(chromeHex: pageBackgroundHex) != nil
    }

    func resolvedPageBackgroundUIColor(dark: Bool) -> UIColor {
        if let custom = UIColor(chromeHex: pageBackgroundHex) {
            return custom
        }
        return .systemBackground
    }

    func resolvedPageBackground(dark: Bool) -> Color {
        Color(uiColor: resolvedPageBackgroundUIColor(dark: dark))
    }

    func resetPageBackground() {
        pageBackgroundHex = ""
    }

    /// 根据当前日夜模式和用户设置解析出 UIColor（不含 alpha）
    func resolvedChromeTintBaseColor(dark: Bool) -> UIColor {
        if let custom = UIColor(chromeHex: chromeTintHex) {
            return custom
        }
        return dark
            ? UIColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1)
            : UIColor(red: 0.89, green: 0.89, blue: 0.91, alpha: 1)
    }

    /// 恢复顶栏与底栏默认外观与滚动行为
    func resetChromeBarAppearance() {
        chromeGlassStyleRaw = ChromeGlassStyle.liquidRegular.rawValue
        topChromeGlassStyleRaw = ChromeGlassStyle.liquidRegular.rawValue
        bottomChromeGlassStyleRaw = ChromeGlassStyle.liquidRegular.rawValue
        chromeTintHex = ""
        chromeTintAlpha = 0.58
        chromeBorderAlpha = 0.10
        topBarAutoHide = true
        bottomBarAutoHide = true
        topBarHeight = 46.0
        bottomBarHeight = 64.0
    }

    static let accents: [(String, Color)] = [
        ("橙", .orange), ("蓝", .blue), ("绿", .green), ("红", .red),
        ("紫", .purple), ("粉", .pink), ("青", .teal), ("靛", .indigo)
    ]
    var accent: Color { Self.accents[min(max(accentIndex, 0), Self.accents.count - 1)].1 }
    var colorScheme: ColorScheme? {
        appearance == "light" ? .light : appearance == "dark" ? .dark : nil
    }
    var fontDesign: Font.Design {
        switch fontName { case "rounded": return .rounded; case "serif": return .serif
        case "mono": return .monospaced; default: return .default }
    }
    init() {
        // 旧「紧凑布局」开关迁移：开=偏小（0.86，约旧紧凑档），
        // 关/没设置过=默认 1.0；只迁移一次，之后以滑杆值为准。
        let d = UserDefaults.standard
        if d.object(forKey: "set.layoutScale") == nil {
            layoutScale = d.bool(forKey: "set.compact") ? 0.86 : 1.0
        }
        // 旧字体档位一次性迁移到连续比例，保留原有字号习惯；
        // 之后以滑杆值为准（fontScale 已存在则不再迁移）。
        if d.object(forKey: "set.fontScale") == nil,
           d.object(forKey: "set.fontSize") != nil {
            let legacy = [0.875, 1.0, 1.125, 1.25][
                min(max(d.integer(forKey: "set.fontSize"), 0), 3)]
            fontScale = legacy
        }
        // 已选旧柔和白 #F8F8FA 的自动换新色 #F5F4F0。
        if pageBackgroundHex.uppercased() == "#F8F8FA" {
            pageBackgroundHex = "#F5F4F0"
        }
    }
    /// 布局大小钳制在滑杆范围，防极端值挤坏/撑爆列表。
    var layout: CGFloat { CGFloat(min(max(layoutScale, 0.8), 1.25)) }
    /// 字号联动幅度减半：布局 80%–125% 时列表字号约 90%–112.5%。
    var layoutFontScale: CGFloat { 1 + (layout - 1) * 0.5 }
    /// 字体比例钳制在滑杆范围，防极端值撑爆布局。
    var clampedFontScale: CGFloat { CGFloat(min(max(fontScale, 0.85), 1.35)) }
    var baseFontSize: CGFloat { clampedFontScale * 16.0 }
    func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * baseFontSize / 16.0, weight: weight, design: fontDesign)
    }
    var effectiveLanguage: String {
        if language != "system" { return language }
        let pref = (Locale.preferredLanguages.first ?? "zh-Hans").lowercased()
        // 先判语言再判地区：en-HK / en-TW 是英文，不误判繁体。
        if pref.hasPrefix("en") { return "en" }
        if pref.hasPrefix("zh-hant") || pref.hasPrefix("zh-tw")
            || pref.hasPrefix("zh-hk") || pref.hasPrefix("zh-mo") {
            return "zh-Hant"
        }
        return "zh-Hans"
    }
    /// Main UI strings only (tab bar, settings, common actions). Post content stays as-is.
    func t(_ key: String) -> String {
        let table: [String: [String: String]] = [
            "首页": ["zh-Hant": "首頁", "en": "Home"],
            "历史": ["zh-Hant": "歷史", "en": "History"],
            "搜索": ["zh-Hant": "搜尋", "en": "Search"],
            "消息": ["zh-Hant": "訊息", "en": "Messages"],
            "我的": ["zh-Hant": "我的", "en": "Me"],
            "设置": ["zh-Hant": "設定", "en": "Settings"],
            "登录": ["zh-Hant": "登入", "en": "Log in"],
            "发帖": ["zh-Hant": "發帖", "en": "New post"],
            "回复": ["zh-Hant": "回覆", "en": "Reply"],
            "取消": ["zh-Hant": "取消", "en": "Cancel"],
            "发送": ["zh-Hant": "傳送", "en": "Send"],
            "写下你的回复": ["zh-Hant": "寫下你的回覆", "en": "Write a reply"],
        ]
        return table[key]?[effectiveLanguage] ?? key
    }
    var inDND: Bool {
        guard dnd else { return false }
        let h = Calendar.current.component(.hour, from: Date())
        return h >= 23 || h < 7
    }
}

/// 收藏帖作者/时间元信息：收藏接口只回 post_id/title/rank，
/// 作者头像、用户名、发帖时间靠本地缓存回填（浏览历史命中
/// 或后台拉详情补齐后持久化），无缓存不显示占位假数据。
struct FavoritePostMeta: Codable, Hashable {
    var author: String
    var authorUID: Int?
    var avatarURL: String?
    var timeText: String
    var category: String
}

// MARK: - Local persistence: history / read / search keywords / stickers
@MainActor
final class LocalStore: ObservableObject {
    static let shared = LocalStore()
    @Published var history: [PostSummary] = []
    /// 收藏元信息持久化缓存（postID -> 作者/时间），重启后仍可回填。
    @Published var favoriteMetaCache: [Int: FavoritePostMeta] = [:]
    @Published var readIDs: Set<Int> = []
    /// 已读顺序（旧→新），readIDs 只保留最近 2000 条防无上限增长。
    private var readOrder: [Int] = []
    private static let readLimit = 2000
    @Published var searchKeywords: [String] = []
    @Published var stickers: [String] = ["😀","😂","🥲","👍","🍗","🔥","🎉","🤔","😅","🙏","💯","🐔"]

    init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "local.history"),
           let v = try? JSONDecoder().decode([PostSummary].self, from: data) { history = v }
        let storedRead = d.array(forKey: "local.read") as? [Int] ?? []
        var seenRead = Set<Int>()
        readOrder = storedRead.filter { seenRead.insert($0).inserted }
        if readOrder.count > Self.readLimit {
            readOrder = Array(readOrder.suffix(Self.readLimit))
        }
        readIDs = Set(readOrder)
        searchKeywords = d.stringArray(forKey: "local.searchKw") ?? []
        if let s = d.stringArray(forKey: "local.stickers"), !s.isEmpty { stickers = s }
        if let data = d.data(forKey: "local.favMeta"),
           let map = try? JSONDecoder().decode([Int: FavoritePostMeta].self, from: data) {
            favoriteMetaCache = map
        }
    }
    /// 收藏元信息本地命中：先查持久化缓存，再查浏览历史。
    func cachedMeta(for postID: Int) -> FavoritePostMeta? {
        if let hit = favoriteMetaCache[postID], !hit.author.isEmpty { return hit }
        if let h = history.first(where: { $0.id == postID }), !h.author.isEmpty {
            return FavoritePostMeta(
                author: h.author,
                authorUID: h.authorUID,
                avatarURL: h.avatarURL,
                timeText: h.timeText,
                category: h.category
            )
        }
        return nil
    }
    func saveFavoriteMeta(postID: Int, meta: FavoritePostMeta) {
        favoriteMetaCache[postID] = meta
        if let data = try? JSONEncoder().encode(favoriteMetaCache) {
            UserDefaults.standard.set(data, forKey: "local.favMeta")
        }
    }
    func recordView(_ p: PostSummary) {
        // 清掉瞬态字段再入历史：从「我的评论」看过某条回复后，
        // 日后从历史记录再点该帖不应误跳到旧楼层。
        var clean = p
        clean.targetFloor = nil
        clean.rowKey = nil
        history.removeAll { $0.id == clean.id }
        history.insert(clean, at: 0)
        if history.count > 200 { history = Array(history.prefix(200)) }
        readOrder.removeAll { $0 == p.id }
        readOrder.append(p.id)
        if readOrder.count > Self.readLimit {
            readOrder = Array(readOrder.suffix(Self.readLimit))
        }
        readIDs = Set(readOrder)
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(history) { d.set(data, forKey: "local.history") }
        d.set(readOrder, forKey: "local.read")
        // 顺手沉淀收藏元信息：之后收藏该帖进收藏列表可直接
        // 回填作者/时间，不必再后台拉详情。无变化不重复写盘。
        if !p.author.isEmpty {
            let meta = FavoritePostMeta(author: p.author, authorUID: p.authorUID,
                                        avatarURL: p.avatarURL, timeText: p.timeText,
                                        category: p.category)
            if favoriteMetaCache[p.id] != meta { saveFavoriteMeta(postID: p.id, meta: meta) }
        }
    }

    /// 进帖/帖子内刷新拿到最新详情后，原地同步已有历史记录的
    /// 标题与元数据：不改变浏览顺序，有变化才写盘；
    /// 同时顺带刷新 favoriteMetaCache（1.5 历史标题同步）。
    func syncHistory(from detail: PostDetail) {
        var changed = false
        if let idx = history.firstIndex(where: { $0.id == detail.id }) {
            var item = history[idx]
            if !detail.title.isEmpty && item.title != detail.title {
                item.title = detail.title
                changed = true
            }
            if !detail.author.isEmpty && item.author != detail.author {
                item.author = detail.author
                changed = true
            }
            if let uid = detail.authorUID, item.authorUID != uid {
                item.authorUID = uid
                changed = true
            }
            if let av = detail.avatarURL, !av.isEmpty, item.avatarURL != av {
                item.avatarURL = av
                changed = true
            }
            if let lv = detail.level, item.level != lv {
                item.level = lv
                changed = true
            }
            if detail.totalComments > item.comments {
                item.comments = detail.totalComments
                changed = true
            }
            if let req = detail.requiredLevel, item.requiredLevel != req {
                item.requiredLevel = req
                changed = true
            }
            if changed {
                history[idx] = item
                if let data = try? JSONEncoder().encode(history) {
                    UserDefaults.standard.set(data, forKey: "local.history")
                }
            }
        }
        if !detail.author.isEmpty {
            let prev = favoriteMetaCache[detail.id]
            let meta = FavoritePostMeta(
                author: detail.author,
                authorUID: detail.authorUID ?? prev?.authorUID,
                avatarURL: detail.avatarURL ?? prev?.avatarURL,
                timeText: detail.timeText.isEmpty ? (prev?.timeText ?? "") : detail.timeText,
                category: prev?.category ?? ""
            )
            if prev != meta { saveFavoriteMeta(postID: detail.id, meta: meta) }
        }
    }
    /// 首页列表刷新时批量同步历史记录中同 ID 帖子的最新标题与
    /// 计数：原地更新、不改变历史排序，有变化才写盘。
    func syncHistory(from posts: [PostSummary]) {
        guard !history.isEmpty, !posts.isEmpty else { return }
        let byID = Dictionary(posts.map { ($0.id, $0) },
                              uniquingKeysWith: { a, _ in a })
        var anyChanged = false
        for idx in history.indices {
            guard let fresh = byID[history[idx].id] else { continue }
            var item = history[idx]
            var changed = false
            if !fresh.title.isEmpty && item.title != fresh.title {
                item.title = fresh.title
                changed = true
            }
            if fresh.views > 0 && item.views != fresh.views {
                item.views = fresh.views
                changed = true
            }
            if fresh.comments > 0 && item.comments != fresh.comments {
                item.comments = fresh.comments
                changed = true
            }
            if item.locked != fresh.locked {
                item.locked = fresh.locked
                changed = true
            }
            if item.requiredLevel != fresh.requiredLevel {
                item.requiredLevel = fresh.requiredLevel
                changed = true
            }
            if let av = fresh.avatarURL, !av.isEmpty, item.avatarURL != av {
                item.avatarURL = av
                changed = true
            }
            if changed {
                history[idx] = item
                anyChanged = true
            }
        }
        if anyChanged, let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: "local.history")
        }
    }
    func clearHistory() {
        history = []; UserDefaults.standard.removeObject(forKey: "local.history")
    }
    func addKeyword(_ k: String) {
        let t = k.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        searchKeywords.removeAll { $0 == t }; searchKeywords.insert(t, at: 0)
        searchKeywords = Array(searchKeywords.prefix(20))
        UserDefaults.standard.set(searchKeywords, forKey: "local.searchKw")
    }
    func clearKeywords() { searchKeywords = []; UserDefaults.standard.removeObject(forKey: "local.searchKw") }
    func saveStickers() { UserDefaults.standard.set(stickers, forKey: "local.stickers") }
}

// MARK: - Local notifications + background refresh
enum NotifyService {
    static let taskID = "com.itachi.nodeswift.refresh"
    static func requestAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }
    static func scheduleBackground() {
        let req = BGAppRefreshTaskRequest(identifier: taskID)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }
    /// BGAppRefreshTask.setTaskCompleted 只能调一次：完成标志
    /// 保证正常结束与 expirationHandler 竞态时只完成一次。
    private final class CompletionGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false
        private let task: BGAppRefreshTask
        init(_ task: BGAppRefreshTask) { self.task = task }
        func complete(success: Bool) {
            lock.lock()
            let first = !completed
            completed = true
            lock.unlock()
            if first { task.setTaskCompleted(success: success) }
        }
    }
    static func handleBackground(_ task: BGAppRefreshTask) {
        scheduleBackground()
        let completion = CompletionGuard(task)
        let work = Task { await check(); completion.complete(success: true) }
        task.expirationHandler = { work.cancel(); completion.complete(success: false) }
    }
    @MainActor static func check() async {
        let s = AppSettings.shared
        guard !Task.isCancelled, (s.notifyKeyword || s.notifyInbox), !s.inDND else { return }
        if s.notifyInbox {
            let n = await MessageRepository().unreadCount()
            let last = UserDefaults.standard.integer(forKey: "notify.lastUnread")
            if n > last { push(title: "NodeSeek", body: "你有 \(n) 条未读消息") }
            UserDefaults.standard.set(n, forKey: "notify.lastUnread")
        }
        if s.notifyKeyword, !Task.isCancelled {
            let kws = s.keywordsText.split(whereSeparator: { ",， ".contains($0) }).map(String.init).filter { !$0.isEmpty }
            guard !kws.isEmpty, let posts = try? await PostRepository().list(category: .all, sort: .newPost, page: 1) else { return }
            var seen = Set(UserDefaults.standard.array(forKey: "notify.seenPosts") as? [Int] ?? [])
            for p in posts where kws.contains(where: { p.title.lowercased().contains($0.lowercased()) }) && !seen.contains(p.id) {
                push(title: "关键词命中", body: p.title); seen.insert(p.id)
            }
            // Set 无序，suffix 会随机丢条目导致重复推送；
            // 按 id 排序保留最大的 500 个（新帖 id 更大）。
            UserDefaults.standard.set(Array(seen.sorted().suffix(500)), forKey: "notify.seenPosts")
        }
    }
    static func push(title: String, body: String) {
        let c = UNMutableNotificationContent(); c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

extension UIColor {
    convenience init?(chromeHex: String) {
        let s = chromeHex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard s.count == 6, let val = UInt32(s, radix: 16) else { return nil }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1)
    }

    var chromeHexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return "#E3E3E8" }
        return String(format: "#%02X%02X%02X",
                      Int(round(min(max(r, 0), 1) * 255)),
                      Int(round(min(max(g, 0), 1) * 255)),
                      Int(round(min(max(b, 0), 1) * 255)))
    }
}
