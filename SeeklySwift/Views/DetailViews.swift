import SwiftUI
import PhotosUI

/// 收藏点击后的确认弹窗（1.1.18 保持：先弹窗确认，点确认
/// 才发请求；收藏 add/remove 可切换）。点赞/鸡腿/点踩单向
/// add 不可取消，确认在 ReactionBar 内按 ReactionKind 文案走。
struct ReactionConfirm: Identifiable {
    let id = UUID()
    var message: String
    var confirmTitle: String
    static func favorite(favorited: Bool) -> ReactionConfirm {
        favorited
            ? ReactionConfirm(message: "确定取消收藏这篇帖子？", confirmTitle: "取消收藏")
            : ReactionConfirm(message: "确定收藏这篇帖子？", confirmTitle: "收藏")
    }
}

@MainActor
final class DetailViewModel: ObservableObject {
    @Published var detail: PostDetail?
    @Published var loading = false
    @Published var refreshing = false
    @Published var error: String?
    @Published var loadedPages = 1
    /// 触底加载下一页失败信息：与 error 分开，详情已显示时
    /// 也能在底部展示可点重试，不卡死在转圈。
    @Published var loadNextError: String?
    /// 已加载各页的平铺评论（按楼层索引）：楼中楼建树的数据源。
    /// 子楼常在父楼的下一页，跨页合并后嵌套关系才不断。
    @Published private(set) var allByFloor: [Int: CommentItem] = [:]
    /// 当前页评论楼层（翻页模式的根楼范围）。
    @Published private(set) var currentPageFloors: [Int] = []
    let postID: Int
    init(postID: Int) { self.postID = postID }
    /// 当前登录账号的已关注 UID 集合与已屏蔽用户名映射（name -> uid）：
    /// 主楼/评论用户名同行「+/✓」「⊘」按钮的状态源，同一作者
    /// 多处出现时点任意一处全部实时同步。
    @Published var followedUIDs: Set<Int> = []
    @Published var blockedUIDByName: [String: Int] = [:]
    @Published var relationBusyUIDs: Set<Int> = []
    private var relationsLoaded = false

    func loadUserRelationsIfNeeded() async {
        guard !relationsLoaded, SessionStore.shared.isLoggedIn else { return }
        relationsLoaded = true
        let repo = PostRepository()
        async let follows = try? repo.connections(kind: "follow")
        async let blocks = try? repo.blockedMembers()
        if let list = await follows {
            followedUIDs = Set(list.map(\.uid))
        }
        if let list = await blocks {
            var map: [String: Int] = [:]
            // 键用接口原始用户名，与主楼/评论 author 对齐匹配。
            for m in list { map[m.name] = m.id }
            blockedUIDByName = map
        }
    }

    func toggleFollow(uid: Int, name: String) async -> String {
        guard !relationBusyUIDs.contains(uid) else { return "" }
        relationBusyUIDs.insert(uid)
        defer { relationBusyUIDs.remove(uid) }
        let currentlyFollowed = followedUIDs.contains(uid)
        do {
            try await ActionRepository().setFollowing(uid: uid, follow: !currentlyFollowed)
            if currentlyFollowed {
                followedUIDs.remove(uid)
                return "已取消关注 \(name)"
            } else {
                followedUIDs.insert(uid)
                return "已关注 \(name)"
            }
        } catch {
            return "操作失败：\(error.localizedDescription)"
        }
    }

    func toggleBlock(uid: Int?, name: String) async -> String {
        let isBlocked = blockedUIDByName[name] != nil
        do {
            if isBlocked {
                guard let targetUID = blockedUIDByName[name] ?? uid, targetUID > 0 else {
                    return "缺少用户 ID，请前往「我的 → 屏蔽」解除"
                }
                try await PostRepository().unblockMember(uid: targetUID)
                blockedUIDByName.removeValue(forKey: name)
                return "已解除屏蔽 \(name)"
            } else {
                try await PostRepository().blockMember(name: name)
                blockedUIDByName[name] = uid ?? 0
                return "已屏蔽 \(name)"
            }
        } catch {
            return "操作失败：\(error.localizedDescription)"
        }
    }
    /// commentTree 缓存：replyText 每打一字都会重算 body，
    /// 树只在评论数据变化（ingest/反应）时重建。
    private var treeVersion = 0
    private var cachedTree: [CommentItem]?
    private var cachedTreeVersion = -1
    private var cachedTreePageMode: Bool?
    private func ingest(_ d: PostDetail, reset: Bool) {
        if reset { allByFloor = [:] }
        for c in d.comments { allByFloor[c.floor] = c }
        currentPageFloors = d.comments.map { $0.floor }
        treeVersion += 1
    }
    private var metaFillTask: Task<Void, Never>?

    /// 后台静默补齐尚未命中缓存的作者等级/天数/标签，回来后
    /// 无感刷新 UI（首屏秒开后徽标约 1 秒平滑补齐）。
    /// uid 集合取已加载全部楼层+主楼：新一轮调度取消旧任务时，
    /// 旧页作者仍在本轮集合里，不会丢回填。
    private func scheduleMetaFill(for d: PostDetail) {
        // 按 楼主 → #1楼 → #2楼… 顺序去重收集，确保首屏可见楼层
        // 排在第一批（旧版无序 Set，前几楼可能被随机排到最后）。
        // detail 楼主兜底：后续页解析无主楼节点时 d.authorUID 为空。
        var seen = Set<Int>()
        var orderedUIDs: [Int] = []
        func appendIfNeeded(_ uid: Int?) {
            guard let u = uid, u > 0, seen.insert(u).inserted else { return }
            orderedUIDs.append(u)
        }
        appendIfNeeded(d.authorUID)
        appendIfNeeded(detail?.authorUID)
        for floor in allByFloor.keys.sorted() {
            appendIfNeeded(allByFloor[floor]?.authorUID)
        }
        guard !orderedUIDs.isEmpty else { return }
        let pid = postID
        metaFillTask?.cancel()
        metaFillTask = Task { [weak self] in
            await PostRepository().fetchMissingAuthorMetasStreaming(
                postID: pid,
                orderedUIDs: orderedUIDs
            ) { batch in
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.applyAuthorMetas(batch)
                }
            }
        }
    }

    private func applyAuthorMetas(_ metas: [Int: AuthorMeta]) {
        func mergeRoles(_ existing: [String], _ extra: [String]) -> [String] {
            var out = existing
            for r in extra where !out.contains(r) { out.append(r) }
            return out
        }
        var changed = false
        for (floor, var c) in allByFloor {
            if let u = c.authorUID, let m = metas[u] {
                var itemChanged = false
                if c.level == nil { c.level = m.level; itemChanged = true }
                if c.joinedDays == nil, let jd = m.joinedDays { c.joinedDays = jd; itemChanged = true }
                let merged = mergeRoles(c.roles, m.roles)
                if merged != c.roles { c.roles = merged; itemChanged = true }
                if itemChanged {
                    allByFloor[floor] = c
                    changed = true
                }
            }
        }
        if var d = detail {
            PostRepository.mergeAuthorMetas(metas, into: &d)
            detail = d
            changed = true
        }
        if changed { treeVersion += 1 }
    }
    /// initialFloor：从「回复/@我」通知进帖子时自动加载目标楼层
    /// 所在页（每页 10 条）。先拉第 1 页保留完整主楼与总页数，
    /// 再加载目标页：翻页模式直接切目标页 preserveMain；连续
    /// 滚动目标页 ≤5 页顺序补齐（楼中楼关系完整），超过 5 页
    /// 直接拉目标页合并，避免高楼层一次几十个请求。目标页拉取
    /// 失败不影响已显示的第 1 页，帖子正常打开不卡死。
    func load(initialFloor: Int? = nil, pageMode: Bool = false,
              opUID: Int? = nil, isRefresh: Bool = false) async {
        loading = true; defer { loading = false }
        do {
            // 楼主 uid 进帖前已知（列表 summary），首次进帖与帖子
            // HTML 并行拉取、首帧合并；下拉刷新不再等待楼主资料
            // （detail 自带缓存快填，缺的由 scheduleMetaFill 补）。
            let pid = postID
            async let firstTask = PostRepository().detail(id: pid, page: 1)
            let opMetaTask: Task<[Int: AuthorMeta], Never>? =
                (!isRefresh && (opUID ?? 0) > 0)
                ? Task {
                    await PostRepository().fetchMissingAuthorMetas(
                        postID: pid, uids: [opUID!])
                }
                : nil
            var first = try await firstTask
            if let opMetaTask, first.authorJoinedDays == nil {
                // 正文回来后最多再等 0.35s 合并楼主加入天数，
                // 超时立刻上屏，未完成由 scheduleMetaFill 回填，
                // 慢 getInfo 不拖死正文首屏。
                let opMetas = await withTaskGroup(
                    of: [Int: AuthorMeta]?.self) { group in
                    group.addTask { await opMetaTask.value }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        return nil
                    }
                    let hit = await group.next() ?? nil
                    group.cancelAll()
                    return hit ?? [:]
                }
                if !opMetas.isEmpty {
                    PostRepository.mergeAuthorMetas(opMetas, into: &first)
                }
            }
            detail = first
            ingest(first, reset: true)
            loadedPages = 1
            error = nil
            loadNextError = nil
            // 回写历史记录最新标题与元数据（不改变浏览顺序）。
            LocalStore.shared.syncHistory(from: first)
            scheduleMetaFill(for: first)

            guard let floor = initialFloor, floor > 0 else { return }
            let targetPage = max(1, (floor - 1) / 10 + 1)
            let clampedPage = min(targetPage, max(first.totalPages, 1))

            if clampedPage > 1 {
                if pageMode {
                    if var target = try? await PostRepository().detail(
                        id: postID, page: clampedPage) {
                        preserveMain(into: &target)
                        detail = target
                        ingest(target, reset: false)
                        loadedPages = clampedPage
                        scheduleMetaFill(for: target)
                    }
                } else {
                    if clampedPage <= 5 {
                        // 并发拉取 2...clampedPage，不再串行逐页等
                        // （跳第 4~5 页耗时不再乘以页数）。
                        let pid = postID
                        let extras: [(Int, PostDetail)] = await withTaskGroup(of: (Int, PostDetail?).self) { group in
                            for pg in 2...clampedPage {
                                group.addTask {
                                    (pg, try? await PostRepository().detail(id: pid, page: pg))
                                }
                            }
                            var out: [(Int, PostDetail)] = []
                            for await (pg, res) in group {
                                if let res { out.append((pg, res)) }
                            }
                            return out.sorted { $0.0 < $1.0 }
                        }
                        for (_, extra) in extras { ingest(extra, reset: false) }
                    } else if let target = try? await PostRepository().detail(
                        id: postID, page: clampedPage) {
                        ingest(target, reset: false)
                    }
                    loadedPages = clampedPage
                }
            }

            // 邻页兜底：删楼或主楼编号偏移时目标 floor 可能落在
            // clampedPage ± 1 页，缺失才补拉，不多发请求。
            if allByFloor[floor] == nil {
                let total = max(detail?.totalPages ?? first.totalPages, 1)
                let candidates = [clampedPage - 1, clampedPage + 1]
                    .filter { $0 >= 1 && $0 <= total && $0 != clampedPage }
                for pg in candidates {
                    if var neighbor = try? await PostRepository().detail(id: postID, page: pg) {
                        if pageMode {
                            preserveMain(into: &neighbor)
                            detail = neighbor
                            ingest(neighbor, reset: false)
                            loadedPages = pg
                        } else {
                            ingest(neighbor, reset: false)
                            loadedPages = max(loadedPages, pg)
                        }
                        scheduleMetaFill(for: neighbor)
                        if allByFloor[floor] != nil { break }
                    }
                }
            }

            if !pageMode, var merged = detail {
                merged.comments = allByFloor.values.sorted { $0.floor < $1.floor }
                detail = merged
                scheduleMetaFill(for: merged)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
    func loadNextPage() async {
        guard let d = detail, loadedPages < d.totalPages, !loading else { return }
        let nextPage = loadedPages + 1
        loading = true; loadNextError = nil
        defer { loading = false }
        do {
            let next = try await PostRepository().detail(id: postID, page: nextPage)
            // await 后读最新 detail 再合并：请求期间的点赞/鸡腿/
            // 收藏等互动态不被请求前的旧快照覆盖。
            guard var merged = detail else { return }
            let ids = Set(merged.comments.map { $0.id })
            merged.comments += next.comments.filter { !ids.contains($0.id) }
            merged.totalPages = next.totalPages
            detail = merged; ingest(next, reset: false)
            loadedPages = max(loadedPages, nextPage)
            scheduleMetaFill(for: next)
        } catch { self.loadNextError = error.localizedDescription }
    }
    func goPage(_ p: Int) async {
        loading = true; defer { loading = false }
        do {
            var d = try await PostRepository().detail(id: postID, page: p)
            preserveMain(into: &d)
            detail = d; ingest(d, reset: false)
            loadedPages = p
            scheduleMetaFill(for: d)
        } catch { self.error = error.localizedDescription }
    }

    /// 底部「刷新最新回复」：不跳回顶部、不清已加载评论，
    /// 楼中楼展开状态靠行 identity 保留。
    /// 翻页模式刷新当前页并更新总页数；连续滚动模式拉最后一页
    /// 拿新总页数，中间缺的页补齐合并，新回复直接接在后面。
    func refreshLatest(pageMode: Bool) async {
        guard !refreshing else { return }
        guard let d = detail else { await load(); return }
        refreshing = true
        defer { refreshing = false }
        do {
            if pageMode {
                let page = loadedPages
                var nd = try await PostRepository().detail(id: postID, page: page)
                preserveMain(into: &nd)
                detail = nd
                ingest(nd, reset: false)
                loadedPages = page
                if page == 1 { LocalStore.shared.syncHistory(from: nd) }
            } else if d.totalPages <= 1 {
                var nd = try await PostRepository().detail(id: postID, page: 1)
                preserveMain(into: &nd)
                LocalStore.shared.syncHistory(from: nd)
                if nd.totalPages <= 1 {
                    detail = nd
                    ingest(nd, reset: true)
                    loadedPages = 1
                } else {
                    // 已有新页：主楼用新数据，继续走下面补页逻辑
                    detail = nd
                    ingest(nd, reset: false)
                    loadedPages = 1
                    let last = try await PostRepository().detail(
                        id: postID, page: nd.totalPages)
                    await refreshLatestPages(from: last)
                }
            } else {
                let last = try await PostRepository().detail(
                    id: postID, page: d.totalPages)
                await refreshLatestPages(from: last)
            }
            error = nil; loadNextError = nil
            if let d = detail { scheduleMetaFill(for: d) }
        } catch { self.error = error.localizedDescription }
    }
    /// last 为刚拉到的原最后一页（带新总页数/总回复数）。
    private func refreshLatestPages(from last: PostDetail) async {
        guard detail != nil else { return }
        let newTotal = max(last.totalPages, 1)
        // 覆盖 (loadedPages+1)...newTotal（含新增的末页），
        // 只跳过已拉到的 last.page 本身，避免新末页永不被请求。
        if loadedPages < newTotal {
            for page in (loadedPages + 1)...newTotal where page != last.page {
                if let extra = try? await PostRepository().detail(id: postID, page: page) {
                    ingest(extra, reset: false)
                }
            }
        }
        ingest(last, reset: false)
        // 补页 await 期间的互动态保留：合并进最新 detail。
        guard var merged = detail else { return }
        merged.totalPages = newTotal
        merged.totalComments = last.totalComments
        merged.comments = allByFloor.values.sorted { $0.floor < $1.floor }
        detail = merged
        // 连续滚动已补齐到最后一页
        loadedPages = newTotal
    }

    /// 后续页没有主楼节点，解析出的主楼计数/状态是 0/false，
    /// 换页/刷新时保留已加载的主楼反应数据，不显示假 0。
    private func preserveMain(into nd: inout PostDetail) {
        guard nd.mainCommentID == nil, let old = detail else { return }
        nd.likes = old.likes; nd.chicken = old.chicken
        nd.dislikes = old.dislikes; nd.favorites = old.favorites
        nd.favorited = old.favorited; nd.upvoted = old.upvoted
        nd.chickened = old.chickened; nd.disliked = old.disliked
        nd.mainCommentID = old.mainCommentID
        if nd.editedTimeText == nil { nd.editedTimeText = old.editedTimeText }
        if nd.signature == nil { nd.signature = old.signature }
    }
    /// 主楼三动作成功后即时更新数量与选中态（单向 add）。
    /// current 为服务端返回的最新数量，没带时按 +1（不低于 0）。
    func applyMainReaction(kind: ReactionKind, remove: Bool, current: Int?) {
        guard var d = detail else { return }
        let delta = remove ? -1 : 1
        switch kind {
        case .like:
            d.upvoted = !remove; d.likes = current ?? max(0, d.likes + delta)
        case .chicken:
            d.chickened = !remove; d.chicken = current ?? max(0, d.chicken + delta)
        case .dislike:
            d.disliked = !remove; d.dislikes = current ?? max(0, d.dislikes + delta)
        }
        detail = d
    }
    /// 收藏切换成功后即时更新（current 为 postCollectionCount）。
    func applyMainFavorite(favorited: Bool, current: Int?) {
        guard var d = detail else { return }
        d.favorited = favorited
        d.favorites = current ?? max(0, d.favorites + (favorited ? 1 : -1))
        detail = d
    }
    /// 评论/楼中楼三动作成功后即时更新（allByFloor 是建树
    /// 数据源，detail.comments 同步一份）。
    func applyCommentReaction(commentID: Int, kind: ReactionKind,
                              remove: Bool, current: Int?) {
        func bump(_ c: inout CommentItem) {
            let delta = remove ? -1 : 1
            switch kind {
            case .like:
                c.upvoted = !remove; c.likes = current ?? max(0, c.likes + delta)
            case .chicken:
                c.chickened = !remove; c.chicken = current ?? max(0, c.chicken + delta)
            case .dislike:
                c.disliked = !remove; c.dislikes = current ?? max(0, c.dislikes + delta)
            }
        }
        for (floor, var c) in allByFloor where c.commentID == commentID {
            bump(&c); allByFloor[floor] = c
        }
        if var d = detail {
            for i in d.comments.indices where d.comments[i].commentID == commentID {
                bump(&d.comments[i])
            }
            detail = d
        }
        treeVersion += 1
    }

    /// 楼中楼只套一层：根楼下全部后代（回复根楼的、回复子楼的、
    /// 更深的）平铺在同一层 children 里，不再逐层嵌套，子楼从
    /// 主列表移除、不重复；每个根楼线程只有一个展开/收起。
    /// 连续滚动：全部已加载评论建树，父楼未加载的子楼暂作根楼。
    /// 翻页：根楼只取当前页（父楼不在本页的子楼在本页作根楼显示，
    /// 带「回复 @对方」），其后代从全部已加载页里平铺挂在它下一层。
    /// 包含 targetFloor 的根楼号（目标本身是根楼返回自身，
    /// 在楼中楼内返回父根楼，找不到返回 nil）：跳楼层先物化根楼。
    func rootFloorContaining(_ targetFloor: Int, pageMode: Bool) -> Int? {
        let tree = commentTree(pageMode: pageMode)
        for root in tree {
            if root.floor == targetFloor { return root.floor }
            if root.children.contains(where: { $0.floor == targetFloor }) {
                return root.floor
            }
        }
        return nil
    }

    func commentTree(pageMode: Bool) -> [CommentItem] {
        if let cachedTree, cachedTreeVersion == treeVersion,
           cachedTreePageMode == pageMode {
            return cachedTree
        }
        let all = allByFloor
        var childrenOf: [Int: [CommentItem]] = [:]
        for c in all.values {
            if let p = c.parentFloor, p != c.floor, all[p] != nil {
                childrenOf[p, default: []].append(c)
            }
        }
        /// 某楼下的全部后代（不限层数），visited 防环：
        /// 自回复/互相引用成环时不无限递归、根楼不重复出现。
        func descendants(of floor: Int, visited: inout Set<Int>) -> [CommentItem] {
            guard visited.insert(floor).inserted else { return [] }
            var out: [CommentItem] = []
            for child in childrenOf[floor] ?? [] where !visited.contains(child.floor) {
                out.append(child)
                out += descendants(of: child.floor, visited: &visited)
            }
            return out
        }
        // 只套一层：全部后代按楼层号平铺在根楼下一层，子楼自身
        // children 清空，不再有各自的展开/收起，一条不丢。
        func build(_ c: CommentItem) -> CommentItem {
            var visited: Set<Int> = []
            var out = c
            out.children = descendants(of: c.floor, visited: &visited)
                .sorted { $0.floor < $1.floor }
                .map { var child = $0; child.children = []; return child }
            return out
        }
        let rootFloors: [Int]
        if pageMode {
            let pageSet = Set(currentPageFloors)
            rootFloors = currentPageFloors.filter { f in
                guard let c = all[f] else { return false }
                guard let p = c.parentFloor else { return true }
                // 自回复（parentFloor == floor）视为根楼，不丢弃。
                return p == c.floor || !pageSet.contains(p)
            }
        } else {
            rootFloors = all.values
                .filter {
                    $0.parentFloor == nil || $0.parentFloor == $0.floor
                        || all[$0.parentFloor!] == nil
                }
                .map { $0.floor }
        }
        let result = rootFloors.sorted().compactMap { all[$0] }
            .map { build($0) }
        cachedTree = result
        cachedTreeVersion = treeVersion
        cachedTreePageMode = pageMode
        return result
    }
}

struct PostDetailView: View {
    var summary: PostSummary
    /// 通知跳楼层目标（nil = 普通进入，从主楼看起）。
    var initialFloor: Int? = nil
    @Environment(\.dismiss) var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var settings: AppSettings
    @StateObject private var vm: DetailViewModel
    @State private var showEditPost = false
    @State private var showLotterySheet = false
    /// 评论「重新编辑」弹窗提升到详情根视图：原先挂在
    /// LazyVStack 内的 CommentRow 上，键盘弹出改安全区触发行
    /// 重建，编辑器第一响应者被打断，键盘闪退、界面闪烁。
    /// 「回复某楼」改底部停靠回复栏，状态同样在根视图持有。
    @State private var editingComment: CommentItem?
    @State private var replyingComment: CommentItem?
    @State private var highlightedFloor: Int? = nil
    @State private var didJumpToInitialFloor = false
    @State private var pendingReaction: ReactionConfirm?
    /// 屏蔽/解除屏蔽二次确认目标（防误触，确认后才发请求）。
    struct PendingBlockTarget: Identifiable {
        let id = UUID()
        let uid: Int?
        let name: String
        let currentlyBlocked: Bool
    }
    @State private var pendingBlock: PendingBlockTarget?
    @State private var reacting = false
    @State private var showLogin = false
    @State private var showReply = false
    @State private var replyText = ""
    @State private var sending = false
    @State private var toast: String?
    @State private var translated: String?
    @State private var translating = false
    @State private var showStickers = false
    /// 底部停靠回复栏原地预览开关（回复某楼不再弹大窗口）。
    @State private var showInlinePreview = false
    /// @提及/签名链接导航目标：照 Seekly 视频正常推入对方主页
    /// （右滑推入、左滑返回），不用 fullScreenCover。
    /// 之前点不动的根因是站内链接没被 openURL 拦截（1.1.1 已修），
    /// 不是目的地注册冲突；本目标类型与行内头像/用户名的
    /// isPresented 目的地、列表的 PostSummary 目的地类型各不相同，
    /// 同栈多份注册互不干扰。
    /// 详情内全部原生跳转（正文/引用/楼中楼/签名 @、头像/用户名、
    /// 站内帖子链接）共用这一个目的地，照 NS Connect
    /// showDetailDestination 单一 pushViewController 路线。
    /// 旧版 mention/post 两个 navigationDestination(item:) 再叠
    /// 每行头像/用户名的 isPresented 目的地与菜单 NavigationLink，
    /// 同栈多份注册真机推送不可靠，@ 点击落到网页。
    @State private var target: DetailTarget?
    enum DetailTarget: Identifiable, Hashable {
        case mention(uid: Int, name: String)
        case post(pid: Int)
        case ruling(query: String)
        var id: String {
            switch self {
            case .mention(let uid, let name): return "u-\(uid)-\(name)"
            case .post(let pid): return "p-\(pid)"
            case .ruling(let q): return "r-\(q)"
            }
        }
    }
    /// 下拉刷新可见转圈：只在下拉触发时显示，触底加载下一页/
    /// 翻页的 vm.loading 不在顶部冒转圈顶开正文。
    @State private var pullRefreshing = false
    @State private var exportingPDF = false
    @State private var exportedPDF: ExportedPDFFile?
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showNodeImageAuth = false
    @State private var uploadingImage = false
    @FocusState private var replyFocused: Bool
    @EnvironmentObject var local: LocalStore
    @EnvironmentObject var session: SessionStore

    private var replyTargetDescription: String {
        let author = vm.detail?.author ?? summary.author
        return author.isEmpty ? "回复主楼" : "回复主楼 · \(author)"
    }
    init(summary: PostSummary, initialFloor: Int? = nil) {
        self.summary = summary
        self.initialFloor = initialFloor
        _vm = StateObject(wrappedValue: DetailViewModel(postID: summary.id))
    }

    /// 快捷回复多选传图（最多 9 张，1.2）：按选择顺序逐张
    /// 上传，toast 显示「正在上传图片 i/N」，单张失败不丢
    /// 已成功图片。独立方法避免 body 类型推断超时。
    private func handlePickedPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        guard !uploadingImage else { photoItems = []; return }
        uploadingImage = true
        Task {
            defer {
                uploadingImage = false
                photoItems = []
            }
            let result = await MultiImageUploader.upload(items: items) { current, total, _ in
                if total > 1 {
                    Task { @MainActor in toast = "正在上传图片 \(current)/\(total)…" }
                }
            }
            if !result.urls.isEmpty {
                if !replyText.isEmpty && !replyText.hasSuffix("\n") { replyText += "\n" }
                replyText += result.urls.map { "![图片](\($0))" }.joined(separator: "\n") + "\n"
                replyFocused = true
            }
            if result.failedCount > 0 {
                toast = result.urls.isEmpty
                    ? "图片上传失败：\(result.lastError ?? "")"
                    : "已上传 \(result.urls.count) 张，\(result.failedCount) 张失败"
            } else if result.urls.count > 1 {
                toast = "已插入 \(result.urls.count) 张图片"
            }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollViewReader { proxy in
                ScrollView {
                    // 外层普通 VStack：主楼永远不被懒加载卸载重建，
                    // 滑到底部不再因主楼图片高度塌陷跳回一楼
                    // （1.1.37）；仅评论列表在 content 内懒加载。
                    VStack(alignment: .leading, spacing: 0) {
                        if pullRefreshing && vm.detail != nil {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在刷新…")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .transition(.opacity)
                        }
                        if let d = vm.detail {
                            content(d)
                        } else if vm.loading {
                            ProgressView().frame(maxWidth: .infinity).padding(40)
                        } else if let e = vm.error {
                            VStack(spacing: 10) {
                                Text(e).font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
                                Button("重试") {
                                    Task {
                                        await vm.load(initialFloor: initialFloor,
                                                      pageMode: settings.commentMode != "scroll",
                                                      opUID: summary.authorUID)
                                    }
                                }
                            }.frame(maxWidth: .infinity).padding(30)
                        }
                    }
                    .hideSystemRefreshIndicator()
                }
                .animation(.easeInOut(duration: 0.2), value: pullRefreshing)
                .refreshable {
                    pullRefreshing = true
                    await vm.load(opUID: summary.authorUID, isRefresh: true)
                    pullRefreshing = false
                }
                .scrollBounceBehavior(.always)
                .task {
                    Task { await vm.loadUserRelationsIfNeeded() }
                    guard vm.detail == nil else { return }
                    let isPageMode = settings.commentMode != "scroll"
                    await vm.load(initialFloor: initialFloor, pageMode: isPageMode,
                                  opUID: summary.authorUID)
                    guard let floor = initialFloor, floor > 0,
                          !didJumpToInitialFloor else { return }
                    didJumpToInitialFloor = true
                    await scrollToInitialFloor(proxy: proxy, floor: floor,
                                               pageMode: isPageMode)
                }
            }
            replyBar
        }
        // 发起抽奖方案 A：居中液态毛玻璃浮窗（替代原 sheet），
        // 挂详情根视图顶层，点遮罩/取消收起。
        .overlay {
            if showLotterySheet, let d = vm.detail {
                LotteryCreateModalView(
                    detail: d,
                    fallbackRank: summary.requiredLevel ?? 0,
                    onCancel: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            showLotterySheet = false
                        }
                    },
                    onSaved: {
                        toast = "开奖链接已添加到帖子底部"
                        Task { await vm.load(opUID: summary.authorUID, isRefresh: true) }
                    }
                )
                .zIndex(50)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.86),
                   value: showLotterySheet)
        // 详情页浅灰底（参考图 2）：顶栏与模块隔离带透出
        // systemGroupedBackground；用户自定义背景底色时
        // 优先用自定义色，分层模块仍为白/深灰不打架。
        .background(detailPageBackground.ignoresSafeArea())
        .hidesBottomBar()
        .navigationBarHidden(true)
        // 隐藏导航栏 push 时系统会关左滑返回：本页挂载即重新
        // 启用所属栈手势（消息等独立 NavigationStack 同样生效）。
        .background(SwipeBackEnabler())
        .navigationDestination(item: $target) { t in
            switch t {
            case .mention(let uid, let name):
                UserProfileView(uid: uid, name: name)
            case .post(let pid):
                PostDetailView(summary: PostSummary(
                    id: pid, title: "", author: "", authorUID: nil,
                    avatarURL: nil, level: nil, timeText: "", category: "",
                    views: 0, comments: 0, countsKnown: false))
            case .ruling(let query):
                RulingRecordsView(initialQuery: query)
            }
        }
        .sheet(isPresented: $showReply) {
            // 展开大编辑器带入停靠栏草稿；回复某楼时隐藏前缀
            // 与回复对象一并带入，楼中楼关系不丢，发送后清除。
            EditorSheet(mode: .reply(
                postID: summary.id, initial: replyText,
                expandFormats: true,
                replyTarget: replyingComment.map {
                    "回复 #\($0.floor) @\($0.author)"
                } ?? replyTargetDescription,
                hiddenPrefix: hiddenReplyPrefix)) {
                replyText = ""
                replyingComment = nil
                showInlinePreview = false
                // 多页帖回复后只刷新最新页，不重置回第 1 页。
                Task {
                    await vm.refreshLatest(
                        pageMode: settings.commentMode != "scroll")
                }
            }
            .presentationDetents([.large])
            .presentationBackground(.clear)
        }
        .sheet(isPresented: $showNodeImageAuth) {
            NodeImageAuthSheet { showPhotoPicker = true }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $photoItems,
            maxSelectionCount: 9,
            matching: .images
        )
        .onChange(of: photoItems) { _, items in
            handlePickedPhotos(items)
        }
        .sheet(isPresented: $showEditPost) {
            if let d = vm.detail {
                EditorSheet(mode: .editPost(postID: d.id, title: d.title,
                                            content: d.rawContent,
                                            category: Category.fromSlug(d.categorySlug) ?? .daily,
                                            rank: d.requiredLevel ?? summary.requiredLevel ?? 0)) {
                    Task {
                        await vm.refreshLatest(
                            pageMode: settings.commentMode != "scroll")
                    }
                }
            }
        }
        .sheet(item: $editingComment) { c in
            EditorSheet(mode: .edit(commentID: c.id, initial: c.rawText)) {
                Task {
                    await vm.refreshLatest(
                        pageMode: settings.commentMode != "scroll")
                }
            }
            .presentationDetents([.large])
            .presentationBackground(.clear)
        }
        // toast 改非模态浮层 banner（见下方 overlay）：不再与
        // ReactionBar 确认 alert / 收藏确认 alert 抢呈现丢提示。
        // alert 只留收藏确认；三动作确认弹窗在 ReactionBar 内。
        .alert(Text("确认操作"),
               isPresented: Binding(
                get: { pendingReaction != nil },
                set: { if !$0 { pendingReaction = nil } })) {
            if let pending = pendingReaction {
                Button("取消", role: .cancel) {}
                Button(pending.confirmTitle) {
                    Task { await performFavorite() }
                }
            }
        } message: {
            Text(pendingReaction?.message ?? "")
        }
        .alert(
            pendingBlock?.currentlyBlocked == true ? "解除屏蔽" : "确认屏蔽",
            isPresented: Binding(
                get: { pendingBlock != nil },
                set: { if !$0 { pendingBlock = nil } }
            ),
            presenting: pendingBlock
        ) { target in
            Button("取消", role: .cancel) {}
            Button(target.currentlyBlocked ? "解除屏蔽" : "屏蔽",
                   role: target.currentlyBlocked ? nil : .destructive) {
                Task {
                    let msg = await vm.toggleBlock(uid: target.uid, name: target.name)
                    if !msg.isEmpty { toast = msg }
                }
            }
        } message: { target in
            Text(target.currentlyBlocked
                 ? "确定解除对 \(target.name) 的屏蔽？"
                 : "确定屏蔽 \(target.name)？屏蔽后将不再看到 TA 的帖子与评论。")
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(settings.font(14))
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                    .padding(.horizontal, 24)
                    .padding(.top, 64)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onTapGesture { self.toast = nil }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: toast)
        .task(id: toast) {
            guard toast != nil else { return }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { toast = nil }
        }
        .sheet(isPresented: $showLogin) { LoginSheet() }
        .sheet(item: $exportedPDF) { file in ShareSheet(items: [file.url]) }
        // 跳转任务被 push 取消时高亮不残留。
        .onDisappear { highlightedFloor = nil }
    }

    /// 主楼/评论「+ / ✓」关注：未登录先登录，成功/失败都 toast 真实结果。
    /// 多阶段稳健跳楼层：先物化根楼（兼容 LazyVStack 与楼中楼），
    /// 再精确定位，图片排版完成后二次校准防漂移；楼层不存在/
    /// 已删时 scrollTo 无此 id 自动无操作，不卡死。
    @MainActor
    private func scrollToInitialFloor(proxy: ScrollViewProxy, floor: Int,
                                      pageMode: Bool) async {
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        if let rootFloor = vm.rootFloorContaining(floor, pageMode: pageMode),
           rootFloor != floor {
            proxy.scrollTo("floor-\(rootFloor)", anchor: .top)
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
        }
        withAnimation(.easeInOut(duration: 0.3)) {
            proxy.scrollTo("floor-\(floor)", anchor: .center)
        }
        highlightedFloor = floor
        try? await Task.sleep(nanoseconds: 380_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo("floor-\(floor)", anchor: .center)
        }
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        if !Task.isCancelled, highlightedFloor == floor {
            withAnimation(.easeOut(duration: 0.4)) {
                highlightedFloor = nil
            }
        }
    }

    private func handleFollowTap(uid: Int, name: String) {
        guard session.isLoggedIn else { showLogin = true; return }
        Task {
            let msg = await vm.toggleFollow(uid: uid, name: name)
            if !msg.isEmpty { toast = msg }
        }
    }
    /// 主楼/评论「⊘」屏蔽：未登录先登录，已登录弹二次确认防误触。
    private func handleBlockTap(uid: Int?, name: String) {
        guard session.isLoggedIn else { showLogin = true; return }
        pendingBlock = PendingBlockTarget(
            uid: uid, name: name,
            currentlyBlocked: vm.blockedUIDByName[name] != nil)
    }

    private func exportToPDF() async {
        guard let d = vm.detail, !exportingPDF else { return }
        exportingPDF = true
        toast = "正在打包 PDF…"
        defer { exportingPDF = false }
        let comments = vm.allByFloor.values.sorted { $0.floor < $1.floor }
        do {
            let url = try await PostPDFExporter.export(detail: d, comments: comments)
            toast = nil
            exportedPDF = ExportedPDFFile(url: url)
        } catch {
            toast = "PDF 生成失败：\(error.localizedDescription)"
        }
    }

    private var navTitle: String {
        if let t = vm.detail?.title, !t.isEmpty { return t }
        if !summary.title.isEmpty { return summary.title }
        return "帖子详情"
    }

    private var navSubtitle: String {
        var parts: [String] = []
        if let cat = Category.fromSlug(vm.detail?.categorySlug)?.rawValue {
            parts.append(cat)
        } else if let cat = Category(rawValue: summary.category)?.rawValue {
            parts.append(cat)
        } else if !summary.category.isEmpty, summary.category.count <= 8 {
            parts.append(summary.category)
        }
        if let d = vm.detail {
            parts.append("\(d.totalComments) 条回复")
        } else if summary.countsKnown != false {
            parts.append("\(summary.comments) 条回复")
        }
        return parts.joined(separator: " · ")
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassCapsule(radius: 22)

            VStack(spacing: 1) {
                Text(navTitle)
                    .font(settings.font(15, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !navSubtitle.isEmpty {
                    Text(navSubtitle)
                        .font(settings.font(11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 8) {
                if settings.translateEnabled {
                    Button { Task { await translate() } } label: {
                        if translating { ProgressView() }
                        else { Image(systemName: "character.bubble").font(.system(size: 16)) }
                    }
                    .buttonStyle(.plain)
                    .frame(width: 44, height: 44).glassCapsule(radius: 22)
                }
                // 1.1.24 去掉顶栏分享按钮：复制链接/ID 在更多菜单里。
                Menu {
                    Button {
                        UIPasteboard.general.string = "\(NSConfig.base)/post-\(summary.id)-1"
                        toast = "帖子链接已复制"
                    } label: { Label("复制帖子链接", systemImage: "link") }
                    Button {
                        UIPasteboard.general.string = "\(summary.id)"
                        toast = "帖子 ID 已复制"
                    } label: { Label("复制帖子 ID", systemImage: "number") }
                    Button { Task { await vm.load(opUID: summary.authorUID, isRefresh: true) } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    Button { showReply = true } label: { Label("回复", systemImage: "square.and.pencil") }
                    Button { Task { await exportToPDF() } } label: {
                        Label(exportingPDF ? "正在生成 PDF…" : "打包成 PDF", systemImage: "doc.richtext")
                    }
                    .disabled(exportingPDF || vm.detail == nil)
                    if let d = vm.detail, let uid = d.authorUID ?? summary.authorUID,
                       uid == session.currentUser?.uid {
                        Button { showEditPost = true } label: { Label("编辑帖子", systemImage: "pencil") }
                        Button { showLotterySheet = true } label: { Label("抽奖", systemImage: "gift") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44)
                }
                .glassCapsule(radius: 22)
            }
        }
        .foregroundColor(.primary)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    /// 详情页底色：自定义背景优先，否则浅灰分组底
    /// （深色自动纯黑），顶栏与隔离带透出此色。
    private var detailPageBackground: Color {
        if settings.hasCustomPageBackground {
            return settings.resolvedPageBackground(dark: colorScheme == .dark)
        }
        return Color(.systemGroupedBackground)
    }

    /// 主楼/评论模块底色：浅色纯白；深色用次级分组底
    /// （#1C1C1E）与纯黑页底拉开层次，不刺眼。
    private var detailModuleBackground: Color {
        colorScheme == .dark
            ? Color(.secondarySystemGroupedBackground)
            : Color(.systemBackground)
    }

    /// 主楼独立纯白模块（参考图 2：与浅灰顶栏、下方
    /// 评论模块分层）。外层普通 VStack 承载、非懒加载，
    /// 滑到底不卸载重建（1.1.37 跳楼层修复不回归）。
    @ViewBuilder
    private func mainPostSection(_ d: PostDetail) -> some View {
        let opUID = d.authorUID ?? summary.authorUID
        let opName = d.author.isEmpty ? summary.author : d.author
        let isSelfOP = opUID != nil && opUID == session.currentUser?.uid
        VStack(alignment: .leading, spacing: 14) {
            // 标题用 RichTextUIView（不可编辑可选择 UITextView）渲染，
            // 支持长按自由划词选局部、全选复制与查询/翻译；
            // 字号缩放/字体设计/行距与 settings.font(20, .bold) 一致。
            // 有权限徽标时 shrinkToFit 按内容收缩，徽标紧邻不被压缩。
            let titleText = d.title.isEmpty ? summary.title : d.title
            let reqLevel = d.requiredLevel ?? summary.requiredLevel
            let hasLevelBadge = (reqLevel ?? 0) > 0
            HStack(alignment: .top, spacing: 8) {
                RichTextUIView(
                    attr: AttributedString(titleText),
                    size: 20,
                    weight: .bold,
                    color: Color.primary,
                    lineSpacing: 3,
                    shrinkToFit: hasLevelBadge
                ) { _ in }
                if let r = reqLevel, r > 0 {
                    Text(r == 255 ? "私密" : "Lv.\(r)")
                        .font(.system(size: 12, weight: .medium)).foregroundColor(.orange)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.orange.opacity(0.14)).cornerRadius(5)
                        .padding(.top, 3)
                        .fixedSize()
                }
            }
            HStack(spacing: 10) {
                UserProfileTap(uid: opUID, name: opName,
                               onTap: { target = .mention(uid: $0, name: $1) }) {
                    AvatarView(uid: opUID, pageURL: d.avatarURL ?? summary.avatarURL,
                               size: 38, name: opName)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        UserProfileTap(uid: opUID, name: opName,
                                       onTap: { target = .mention(uid: $0, name: $1) }) {
                            Text(opName)
                                .font(settings.font(15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .padding(.vertical, 2).contentShape(Rectangle())
                        }
                        OPBadge()
                        if let lv = d.level ?? summary.level {
                            LevelBadge(level: lv, joinedDays: d.authorJoinedDays)
                        }
                        RoleBadges(roles: d.authorRoles,
                                   onBanTap: opName.isEmpty ? nil : {
                                       target = .ruling(query: opName)
                                   })
                        Spacer(minLength: 4)
                        // 关注/屏蔽与用户名同行靠右平齐；自己的帖子不显示。
                        if !isSelfOP && !opName.isEmpty {
                            AuthorQuickActionButtons(
                                uid: opUID,
                                name: opName,
                                isFollowed: opUID.map { vm.followedUIDs.contains($0) } ?? false,
                                isBlocked: vm.blockedUIDByName[opName] != nil,
                                busy: opUID.map { vm.relationBusyUIDs.contains($0) } ?? false,
                                onFollowTap: {
                                    if let uid = opUID { handleFollowTap(uid: uid, name: opName) }
                                },
                                onBlockTap: { handleBlockTap(uid: opUID, name: opName) }
                            )
                        }
                    }
                    HStack(spacing: 6) {
                        Text(d.timeText)
                        if let edited = d.editedTimeText, !edited.isEmpty {
                            Text("·")
                            Text("最后编辑 \(edited)")
                        }
                    }
                    .font(settings.font(13))
                    .foregroundColor(Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
            }
            if let translated {
                Text(translated).font(settings.font(16)).lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(12).background(Color.orange.opacity(0.07)).cornerRadius(10)
            } else {
                BlocksView(blocks: d.blocks,
                           onMention: { target = .mention(uid: $0, name: $1) },
                           onPost: { target = .post(pid: $0) })
            }
            if let lottery = LotteryInfo(detail: d, fallbackTitle: summary.title) {
                LotteryCard(info: lottery,
                            onMention: { target = .mention(uid: $0, name: $1) })
            }
            if settings.showSignature, let sig = d.signature, !sig.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Divider().frame(width: 60)
                    RichTextView(text: sig, fontSize: 14, color: .orange,
                                 onMention: { target = .mention(uid: $0, name: $1) },
                                 onPost: { target = .post(pid: $0) })
                }
            }
            actionRow(d)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(detailModuleBackground)
        .overlay(alignment: .top) { Divider().opacity(0.5) }
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
    }

    @ViewBuilder private func content(_ d: PostDetail) -> some View {
        // 1) 独立主楼模块
        mainPostSection(d)

        // 2) 模块间 8pt 隔离带（透出浅灰/自定义页底）
        Color.clear.frame(height: 8)

        // 3) 独立评论区模块：回复数头与评论列表同落
        // 模块底色。不用 VStack 包裹 LazyVStack（嵌套
        // 会让懒加载失效、整表实现），改为头与列表
        // 各自铺模块底，结构与懒加载行为不变。
        HStack {
            Text(verbatim: "\(d.totalComments) 条回复").font(settings.font(15, weight: .medium)).foregroundColor(.secondary)
            Spacer()
            Text(verbatim: "已加载 \(vm.loadedPages)/\(max(d.totalPages, 1)) 页")
                .font(settings.font(13)).foregroundColor(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(detailModuleBackground)
        .overlay(alignment: .top) { Divider().opacity(0.5) }
        Divider().background(detailModuleBackground)

        // 仅对评论列表使用 LazyVStack，主楼与底部按钮保持稳定高度
        LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(vm.commentTree(pageMode: settings.commentMode != "scroll")) { c in
            CommentRow(comment: c, postID: d.id,
                       onChanged: {
                           Task {
                               await vm.refreshLatest(
                                   pageMode: settings.commentMode != "scroll")
                           }
                       },
                       onMention: { target = .mention(uid: $0, name: $1) },
                       onPost: { target = .post(pid: $0) },
                       onReacted: { cid, kind, remove, current in
                           vm.applyCommentReaction(commentID: cid, kind: kind,
                                                   remove: remove, current: current)
                       },
                       onToast: { toast = $0 },
                       onEdit: { editingComment = $0 },
                       onReplyComment: { c in
                           // 回复某楼改底部停靠回复栏：显示回复
                           // 对象行并聚焦输入框，不再弹大窗口。
                           replyingComment = c
                           showStickers = false
                           showInlinePreview = false
                           replyFocused = true
                       },
                       followedUIDs: vm.followedUIDs,
                       blockedNames: Set(vm.blockedUIDByName.keys),
                       busyUIDs: vm.relationBusyUIDs,
                       onFollowTap: { uid, name in handleFollowTap(uid: uid, name: name) },
                       onBlockTap: { uid, name in handleBlockTap(uid: uid, name: name) },
                       onBanTap: { target = .ruling(query: $0) },
                       highlightedFloor: highlightedFloor,
                       autoExpandForFloor: initialFloor)
            .id("floor-\(c.floor)")
            Divider().padding(.leading, 16)
        }
        }
        .background(detailModuleBackground)
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
        // 分页/刷新在评论模块下方，落在浅灰页底上。
        if settings.commentMode == "scroll" {
            if vm.loadedPages < d.totalPages {
                if let e = vm.loadNextError {
                    Button {
                        Task { await vm.loadNextPage() }
                    } label: {
                        VStack(spacing: 4) {
                            Text(e).font(.footnote).foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                            Text("加载失败，点击重试")
                                .font(settings.font(14)).foregroundColor(settings.accent)
                        }
                        .frame(maxWidth: .infinity).padding(16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    // id 绑定 loadedPages：翻页成功后自动续拉下一页，
                    // 失败切到上方重试按钮，不卡死转圈。
                    ProgressView().frame(maxWidth: .infinity).padding(16)
                        .task(id: vm.loadedPages) { await vm.loadNextPage() }
                }
            }
        } else {
            HStack(spacing: 16) {
                Button("上一页") { Task { await vm.goPage(max(1, vm.loadedPages - 1)) } }
                    .disabled(vm.loadedPages <= 1)
                Text(verbatim: "\(vm.loadedPages)/\(max(d.totalPages, 1))").foregroundColor(.secondary)
                Button("下一页") { Task { await vm.goPage(min(d.totalPages, vm.loadedPages + 1)) } }
                    .disabled(vm.loadedPages >= d.totalPages)
            }
            .frame(maxWidth: .infinity).padding(16)
        }
        // 居中浅灰胶囊「刷新最新回复」（无整行灰底）
        HStack {
            Spacer()
            Button {
                Task {
                    await vm.refreshLatest(
                        pageMode: settings.commentMode != "scroll")
                }
            } label: {
                HStack(spacing: 6) {
                    if vm.refreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(vm.refreshing ? "刷新中…" : "刷新最新回复")
                }
                .font(settings.font(15))
                .foregroundColor(.secondary)
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(vm.refreshing)
            Spacer()
        }
        .padding(.vertical, 20)
        Color.clear.frame(height: 20)
    }

    /// 主楼操作栏：点赞/鸡腿/点踩走 ReactionBar（首次二次确认、
    /// 数量常显含 0、高亮、防连点、单向不可取消），
    /// 收藏保持 1.1.18 确认弹窗 + 数量 + 可切换。
    private func actionRow(_ d: PostDetail) -> some View {
        ReactionBar(
            postID: d.id,
            commentID: d.mainCommentID,
            isMainPost: true,
            targetLabel: "主楼（@\(d.author.isEmpty ? summary.author : d.author)）",
            initialLikes: d.likes,
            initialChicken: d.chicken,
            initialDislikes: d.dislikes,
            initialUpvoted: d.upvoted,
            initialChickened: d.chickened,
            initialDisliked: d.disliked,
            showFavorite: true,
            favorited: d.favorited,
            favoriteCount: d.favorites,
            isLoggedIn: session.isLoggedIn || session.currentUser != nil,
            onToggleFavorite: { requestFavorite(d) },
            onRequireLogin: { showLogin = true },
            onReacted: { kind, remove, current in
                vm.applyMainReaction(kind: kind, remove: remove, current: current)
            },
            onToast: { toast = $0 }
        )
        .disabled(reacting)
    }
    private func requestFavorite(_ d: PostDetail) {
        guard session.isLoggedIn || session.currentUser != nil else {
            showLogin = true
            return
        }
        pendingReaction = .favorite(favorited: d.favorited)
    }
    private func performFavorite() async {
        guard let d = vm.detail, !reacting else { return }
        reacting = true
        defer { reacting = false }
        do {
            let repo = ActionRepository()
            if d.favorited {
                let current = try await repo.unfavorite(postID: d.id)
                vm.applyMainFavorite(favorited: false, current: current)
                toast = "已取消收藏"
            } else {
                let current = try await repo.react(postID: d.id, kind: "favorite")
                vm.applyMainFavorite(favorited: true, current: current)
                toast = "已收藏"
            }
        } catch {
            // 失败不改数量/选中态，弹服务端真实错误
            toast = "操作失败：\(error.localizedDescription)"
        }
    }
    private func translate() async {
        guard let d = vm.detail else { return }
        translating = true; defer { translating = false }
        let text = d.blocks.map { $0.text }.filter { !$0.isEmpty }.joined(separator: "\n")
        do { translated = try await TranslateService().translate(text) }
        catch { toast = error.localizedDescription }
    }

    /// 回复某楼时的隐藏前缀：停靠栏输入框不显示，
    /// 仅在原地预览和发送时自动拼接，楼中楼关系不丢。
    private var hiddenReplyPrefix: String {
        guard let c = replyingComment else { return "" }
        let page = (max(c.floor, 1) - 1) / 10 + 1
        return "@\(c.author) [#\(c.floor)](/post-\(summary.id)-\(page)#\(c.floor)) "
    }

    private var effectiveQuickReply: String {
        hiddenReplyPrefix.isEmpty ? replyText
            : hiddenReplyPrefix + replyText
    }

    private var replyBarExpanded: Bool {
        replyFocused || replyingComment != nil || showStickers
            || showInlinePreview || !replyText.isEmpty
    }

    /// 底部停靠回复栏：回复某楼不再弹大窗口，回复对象行 +
    /// 输入/原地预览 + 精简工具栏 + 发送，紧贴键盘上方，
    /// 上方帖子与评论保持可见可滚动。
    private var replyBar: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(spacing: 8) {
                if let c = replyingComment {
                    replyTargetRow(c)
                }
                if showInlinePreview {
                    inlinePreview
                } else {
                    replyInputRow
                }
                if replyBarExpanded {
                    replyToolbarRow
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)

            // 官方表情包面板（与键盘互斥）
            if showStickers && !replyFocused {
                StickerPickerPanel { token in
                    replyText += token
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(.ultraThinMaterial)
        .animation(.spring(response: 0.28, dampingFraction: 0.86),
                   value: showStickers)
    }

    private func replyTargetRow(_ c: CommentItem) -> some View {
        HStack(spacing: 8) {
            Text("回复 #\(c.floor) @\(c.author)")
                .font(settings.font(13, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    replyingComment = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(Color.secondary.opacity(0.65))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消回复该楼层")
        }
        .padding(.top, 2)
    }

    private var inlinePreview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                BlocksView(blocks: MarkdownRender.blocks(effectiveQuickReply))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .frame(minHeight: 44, maxHeight: 140)
        .background(Color.secondary.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 12,
                                         style: .continuous))
    }

    private var replyInputRow: some View {
        HStack(spacing: 8) {
            TextField(
                replyingComment == nil ? settings.t("写下你的回复") : "",
                text: $replyText,
                axis: .vertical
            )
            .lineLimit(1...5)
            .focused($replyFocused)
            .font(settings.font(15))
            .onChange(of: replyFocused) { _, focused in
                if focused {
                    showStickers = false
                    showInlinePreview = false
                }
            }

            // 未展开态紧凑快捷图标：表情 / 传图 / 展开大编辑器
            if !replyBarExpanded {
                Button {
                    replyFocused = false
                    withAnimation(.spring(response: 0.28,
                                          dampingFraction: 0.86)) {
                        showStickers.toggle()
                    }
                } label: {
                    Image(systemName: "face.smiling")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开表情")
                photoButton
                expandButton
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.secondary.opacity(0.10),
                    in: RoundedRectangle(
                        cornerRadius: replyBarExpanded ? 12 : 20,
                        style: .continuous))
    }

    /// 图片按钮只上传图片（直传 NodeImage 插入回复框）。
    private var photoButton: some View {
        Button {
            if NodeImageKey.isAuthorized { showPhotoPicker = true }
            else { showNodeImageAuth = true }
        } label: {
            if uploadingImage {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("上传图片")
        .disabled(uploadingImage)
    }

    /// 独立展开图标：打开大编辑界面用更多格式，
    /// 带入停靠栏草稿与回复对象（隐藏前缀）。
    private var expandButton: some View {
        Button {
            replyFocused = false
            showStickers = false
            showInlinePreview = false
            showReply = true
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("展开编辑")
    }

    private var replyToolbarRow: some View {
        HStack(spacing: 16) {
            photoButton

            Button {
                replyText += "[链接文字](https://)"
            } label: {
                Image(systemName: "link")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("插入链接")

            Button {
                // 表情/键盘双向切换：面板打开时图标变键盘，
                // 点击直接收起面板并唤起系统键盘。
                let next = !showStickers
                withAnimation(.spring(response: 0.28,
                                      dampingFraction: 0.86)) {
                    showStickers = next
                    if next {
                        replyFocused = false
                        showInlinePreview = false
                    } else {
                        replyFocused = true
                    }
                }
            } label: {
                Image(systemName: showStickers ? "keyboard"
                                               : "face.smiling")
                    .font(.system(size: 18))
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel(showStickers ? "切换键盘" : "打开表情")

            Button {
                replyText += "**加粗文字**"
            } label: {
                Text("B")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("插入粗体")

            Button {
                let next = !showInlinePreview
                if next {
                    replyFocused = false
                    showStickers = false
                }
                withAnimation(.easeInOut(duration: 0.18)) {
                    showInlinePreview = next
                }
            } label: {
                Image(systemName: showInlinePreview ? "eye.fill" : "eye")
                    .font(.system(size: 18))
                    .foregroundColor(showInlinePreview ? settings.accent
                                                       : Color.secondary)
            }
            .accessibilityLabel(showInlinePreview ? "关闭预览" : "预览")

            expandButton

            Spacer()

            Button {
                replyFocused = false
                showStickers = false
                showInlinePreview = false
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 17))
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("收起键盘")

            sendButton
        }
        .buttonStyle(.plain)
        .padding(.top, 2)
    }

    private var sendButton: some View {
        let canSend = !sending && !uploadingImage
            && !replyText.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        return Button {
            Task { await sendQuick() }
        } label: {
            Text(sending ? "…" : settings.t("发送"))
                .font(settings.font(14, weight: .semibold))
                .foregroundColor(canSend ? Color.white : Color.secondary)
                .padding(.horizontal, 16)
                .frame(height: 32)
                .background(
                    canSend ? settings.accent
                            : Color.secondary.opacity(0.16),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
    }

    private func sendQuick() async {
        let payload = effectiveQuickReply
        guard !replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty else { return }
        sending = true; defer { sending = false }
        do {
            try await ActionRepository().reply(postID: summary.id,
                                               content: payload)
            replyText = ""
            replyingComment = nil
            replyFocused = false
            showStickers = false
            showInlinePreview = false
            await vm.refreshLatest(
                pageMode: settings.commentMode != "scroll")
        } catch {
            toast = "发送失败：\(error.localizedDescription)\n内容已保留，可重试"
        }
    }
}

struct CommentRow: View {
    var comment: CommentItem
    var postID: Int
    var onChanged: () -> Void
    var onMention: ((Int, String) -> Void)? = nil
    var onPost: ((Int) -> Void)? = nil
    /// 评论三动作成功回调（commentID, kind, 是否取消,
    /// 服务端最新数量）。
    var onReacted: ((Int, ReactionKind, Bool, Int?) -> Void)? = nil
    /// toast 上抛给详情页非模态 banner，避免与 ReactionBar
    /// 确认 alert 冲突丢提示（本行不再自带 toast alert）。
    var onToast: ((String) -> Void)? = nil
    /// 重新编辑上抛详情根视图弹 sheet（脱离 LazyVStack，防键盘
    /// 弹出时行重建打断第一响应者）；回复某楼上抛根视图激活
    /// 底部停靠回复栏。
    var onEdit: ((CommentItem) -> Void)? = nil
    var onReplyComment: ((CommentItem) -> Void)? = nil
    /// 关注/屏蔽状态与回调（详情根视图统一持有，子楼透传；
    /// 同一作者多楼出现时状态全部同步）。
    var followedUIDs: Set<Int> = []
    var blockedNames: Set<String> = []
    var busyUIDs: Set<Int> = []
    var onFollowTap: ((Int, String) -> Void)? = nil
    var onBlockTap: ((Int?, String) -> Void)? = nil
    /// 处罚红标点击上抛详情根视图跳管理记录（1.5）。
    var onBanTap: ((String) -> Void)? = nil
    /// 楼中楼深度（0=主列表根楼，1=平铺子楼）；只套一层。
    var depth: Int = 0
    /// 根楼作者（子楼实际回复根楼时「回复 @对方」点按带 uid 直推）。
    var parentName: String? = nil
    var parentUID: Int? = nil
    /// 通知跳楼层高亮目标（2 秒后清除）。
    var highlightedFloor: Int? = nil
    /// 目标楼层在子楼中时自动展开（即使关闭自动展开设置）。
    var autoExpandForFloor: Int? = nil
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var session: SessionStore
    @State private var showLogin = false
    @State private var expanded: Bool
    init(comment: CommentItem, postID: Int, onChanged: @escaping () -> Void,
         onMention: ((Int, String) -> Void)? = nil,
         onPost: ((Int) -> Void)? = nil,
         onReacted: ((Int, ReactionKind, Bool, Int?) -> Void)? = nil,
         onToast: ((String) -> Void)? = nil,
         onEdit: ((CommentItem) -> Void)? = nil,
         onReplyComment: ((CommentItem) -> Void)? = nil,
         followedUIDs: Set<Int> = [],
         blockedNames: Set<String> = [],
         busyUIDs: Set<Int> = [],
         onFollowTap: ((Int, String) -> Void)? = nil,
         onBlockTap: ((Int?, String) -> Void)? = nil,
         onBanTap: ((String) -> Void)? = nil,
         depth: Int = 0, parentName: String? = nil, parentUID: Int? = nil,
         highlightedFloor: Int? = nil,
         autoExpandForFloor: Int? = nil) {
        self.comment = comment; self.postID = postID; self.onChanged = onChanged
        self.onMention = onMention
        self.onPost = onPost
        self.onReacted = onReacted
        self.onToast = onToast
        self.onEdit = onEdit
        self.onReplyComment = onReplyComment
        self.followedUIDs = followedUIDs
        self.blockedNames = blockedNames
        self.busyUIDs = busyUIDs
        self.onFollowTap = onFollowTap
        self.onBlockTap = onBlockTap
        self.onBanTap = onBanTap
        self.depth = depth; self.parentName = parentName; self.parentUID = parentUID
        self.highlightedFloor = highlightedFloor
        self.autoExpandForFloor = autoExpandForFloor
        let containsTarget = autoExpandForFloor.map { target in
            comment.children.contains { $0.floor == target }
        } ?? false
        _expanded = State(initialValue: AppSettings.shared.autoExpand || containsTarget)
    }
    /// 显示的「回复 @对方」：嵌套层用父楼作者；根楼若父楼不在本页
    /// （翻页模式）用解析出的 replyToName，关系不断。
    private var replyTo: String? {
        // 只显示本楼实际回复的人：平铺子楼的回复对象可能是同层
        // 另一子楼，不是根楼，不能拿根楼作者兜底显示错人。
        if depth > 0 { return comment.replyToName }
        // 自回复视为根楼，不显示「回复 @自己」。
        guard let p = comment.parentFloor, p != comment.floor else { return nil }
        return comment.replyToName
    }
    /// 嵌套层剥掉指向父楼的引用块和前导 @楼层前缀，只留正文；
    /// 引用别处内容的引用块保留；剥空则保留原文。
    private var displayBlocks: [ContentBlock] {
        guard depth > 0, let parent = comment.parentFloor else { return comment.blocks }
        var blocks = comment.blocks
        if let first = blocks.first, case .quote = first.kind,
           HTMLParse.replyHead(in: first.text, postID: postID)?.floor == parent {
            blocks.removeFirst()
        }
        if let idx = blocks.firstIndex(where: {
            if case .paragraph = $0.kind { return true }; return false
        }), let head = HTMLParse.replyHead(in: blocks[idx].text, postID: postID),
           head.floor == parent {
            blocks[idx].text = (blocks[idx].text as NSString)
                .substring(from: head.length)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if blocks[idx].text.isEmpty { blocks.remove(at: idx) }
        }
        return blocks.isEmpty ? comment.blocks : blocks
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                UserProfileTap(uid: comment.authorUID, name: comment.author,
                               onTap: onMention) {
                    AvatarView(uid: comment.authorUID, pageURL: comment.avatarURL,
                               size: depth > 0 ? 36 : 40, name: comment.author)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        UserProfileTap(uid: comment.authorUID, name: comment.author,
                                       onTap: onMention) {
                            Text(comment.author)
                                .font(settings.font(15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                                .padding(.vertical, 2).contentShape(Rectangle())
                        }
                        if comment.isOP { OPBadge() }
                        if let lv = comment.level {
                            LevelBadge(level: lv, joinedDays: comment.joinedDays)
                        }
                        RoleBadges(roles: comment.roles,
                                   onBanTap: comment.author.isEmpty ? nil : {
                                       onBanTap?(comment.author)
                                   })
                    }
                    HStack(spacing: 6) {
                        Text(comment.timeText)
                        if let edited = comment.editedTimeText, !edited.isEmpty {
                            Text("·")
                            Text("最后编辑 \(edited)")
                        }
                    }
                    .font(settings.font(13))
                    .foregroundColor(Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                }
                Spacer(minLength: 4)
                // 关注/屏蔽与用户名同行靠右平齐；
                // 自己的评论不显示。
                if let cUID = comment.authorUID, cUID != session.currentUser?.uid,
                   !comment.author.isEmpty {
                    AuthorQuickActionButtons(
                        uid: cUID,
                        name: comment.author,
                        isFollowed: followedUIDs.contains(cUID),
                        isBlocked: blockedNames.contains(comment.author),
                        busy: busyUIDs.contains(cUID),
                        onFollowTap: { onFollowTap?(cUID, comment.author) },
                        onBlockTap: { onBlockTap?(cUID, comment.author) }
                    )
                }
                // 分享/三点菜单已移除（1.1 楼层栏精简）；
                // 自己评论保留铅笔入口，重新编辑不丢功能。
                if let authorUID = comment.authorUID,
                   authorUID == session.currentUser?.uid {
                    Button { onEdit?(comment) } label: {
                        Image(systemName: "pencil")
                    }
                    .accessibilityLabel("重新编辑")
                }
                Text(verbatim: "#\(comment.floor)").font(settings.font(13)).foregroundColor(.secondary)
            }
            .font(.system(size: 14)).foregroundColor(.secondary)
            if let replyTo {
                Button {
                    // uid 已知直推；未知按名直推内部主页（主页内
                    // 解析），不等网络解析、解析失败也不落网页。
                    onMention?(replyTo == parentName ? (parentUID ?? 0) : 0, replyTo)
                } label: {
                    Text("回复 @\(replyTo)")
                        .font(settings.font(13)).foregroundColor(.secondary)
                        .padding(.vertical, 2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            BlocksView(blocks: displayBlocks, onMention: onMention, onPost: onPost)
                .padding(.top, replyTo == nil ? 4 : 0)
            if settings.showSignature, let sig = comment.signature, !sig.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Divider().frame(width: 60)
                    // 签名富文本：链接可点（站内进主页/帖子，外链浏览器），@可点
                    RichTextView(text: sig, fontSize: 14, color: .orange,
                                 onMention: onMention, onPost: onPost)
                }
            }
            ReactionBar(
                postID: postID,
                commentID: comment.commentID,
                isMainPost: false,
                targetLabel: "#\(comment.floor) 楼（@\(comment.author)）",
                initialLikes: comment.likes,
                initialChicken: comment.chicken,
                initialDislikes: comment.dislikes,
                initialUpvoted: comment.upvoted,
                initialChickened: comment.chickened,
                initialDisliked: comment.disliked,
                fontSize: 14,
                isLoggedIn: session.isLoggedIn || session.currentUser != nil,
                trailingLabel: settings.t("回复"),
                onTrailingTap: { onReplyComment?(comment) },
                onRequireLogin: { showLogin = true },
                onReacted: { kind, remove, current in
                    if let cid = comment.commentID {
                        onReacted?(cid, kind, remove, current)
                    }
                },
                onToast: { onToast?($0) }
            )
            if !comment.children.isEmpty {
                // 楼中楼只套一层：全部后代同一缩进+竖线平铺在根楼下；
                // 整个线程只有一个展开/收起，在嵌套块底部
                // （「— 收起 ∧」），默认展开与否由设置
                // 「自动展开楼中楼」决定。子楼 children 为空，
                // 不再有各自的展开/收起。
                HStack(alignment: .top, spacing: 12) {
                    Rectangle().fill(Color.secondary.opacity(0.3)).frame(width: 1.5)
                    VStack(alignment: .leading, spacing: 0) {
                        if expanded {
                            ForEach(comment.children) { child in
                                CommentRow(comment: child, postID: postID,
                                           onChanged: onChanged,
                                           onMention: onMention, onPost: onPost,
                                           onReacted: onReacted, onToast: onToast,
                                           onEdit: onEdit,
                                           onReplyComment: onReplyComment,
                                           followedUIDs: followedUIDs,
                                           blockedNames: blockedNames,
                                           busyUIDs: busyUIDs,
                                           onFollowTap: onFollowTap,
                                           onBlockTap: onBlockTap,
                                           onBanTap: onBanTap,
                                           depth: depth + 1,
                                           parentName: comment.author,
                                           parentUID: comment.authorUID,
                                           highlightedFloor: highlightedFloor,
                                           autoExpandForFloor: autoExpandForFloor)
                                .id("floor-\(child.floor)")
                                if child.id != comment.children.last?.id {
                                    Divider()
                                }
                            }
                        }
                        Button {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() }
                        } label: {
                            HStack(spacing: 6) {
                                Text(expanded ? "— 收起" : "— 展开 \(comment.children.count) 条回复")
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 11))
                            }
                            .font(settings.font(13)).foregroundColor(.secondary)
                            .padding(.vertical, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 8)
            }
        }
        .padding(.horizontal, depth > 0 ? 0 : 16)
        .padding(.vertical, depth > 0 ? 10 : 12)
        .background(
            highlightedFloor == comment.floor
                ? settings.accent.opacity(0.14)
                : Color.clear
        )
        .animation(.easeOut(duration: 0.35), value: highlightedFloor)
        // 三动作确认弹窗在 ReactionBar 内；toast 上抛详情页 banner。
        .sheet(isPresented: $showLogin) { LoginSheet() }
    }
}

// MARK: - 点赞 / 鸡腿 / 点踩操作栏（sry 修改说明：二次确认、
// 计数显示、高亮态、防连点；接口单向 add，已操作再点 toast）
// 与文档的适配：数量常显含 0（去掉文档的 >0 判断）；收藏带
// 数量且点按走外层 1.1.18 确认弹窗；未登录点按先走登录页；
// 成功后回调外层同步视图模型（换页/刷新不回退旧计数），
// 数量以服务端 current 为准、没带时本地 +1/-1。
private struct ReactionBar: View {
    let postID: Int
    let commentID: Int?
    let isMainPost: Bool
    let targetLabel: String
    let initialLikes: Int
    let initialChicken: Int
    let initialDislikes: Int
    let initialUpvoted: Bool
    let initialChickened: Bool
    let initialDisliked: Bool
    var fontSize: CGFloat = 15
    var showFavorite: Bool = false
    var favorited: Bool = false
    var favoriteCount: Int = 0
    var isLoggedIn: Bool = true
    var onToggleFavorite: (() -> Void)? = nil
    var trailingLabel: String? = nil
    var onTrailingTap: (() -> Void)? = nil
    var onRequireLogin: (() -> Void)? = nil
    var onReacted: ((ReactionKind, Bool, Int?) -> Void)? = nil
    var onToast: (String) -> Void

    @EnvironmentObject var settings: AppSettings

    @State private var likes: Int
    @State private var chicken: Int
    @State private var dislikes: Int
    @State private var upvoted: Bool
    @State private var chickened: Bool
    @State private var disliked: Bool
    @State private var pendingKind: ReactionKind?
    @State private var submittingKind: ReactionKind?

    init(
        postID: Int,
        commentID: Int?,
        isMainPost: Bool,
        targetLabel: String,
        initialLikes: Int,
        initialChicken: Int,
        initialDislikes: Int,
        initialUpvoted: Bool,
        initialChickened: Bool,
        initialDisliked: Bool,
        fontSize: CGFloat = 15,
        showFavorite: Bool = false,
        favorited: Bool = false,
        favoriteCount: Int = 0,
        isLoggedIn: Bool = true,
        onToggleFavorite: (() -> Void)? = nil,
        trailingLabel: String? = nil,
        onTrailingTap: (() -> Void)? = nil,
        onRequireLogin: (() -> Void)? = nil,
        onReacted: ((ReactionKind, Bool, Int?) -> Void)? = nil,
        onToast: @escaping (String) -> Void
    ) {
        self.postID = postID
        self.commentID = commentID
        self.isMainPost = isMainPost
        self.targetLabel = targetLabel
        self.initialLikes = initialLikes
        self.initialChicken = initialChicken
        self.initialDislikes = initialDislikes
        self.initialUpvoted = initialUpvoted
        self.initialChickened = initialChickened
        self.initialDisliked = initialDisliked
        self.fontSize = fontSize
        self.showFavorite = showFavorite
        self.favorited = favorited
        self.favoriteCount = favoriteCount
        self.isLoggedIn = isLoggedIn
        self.onToggleFavorite = onToggleFavorite
        self.trailingLabel = trailingLabel
        self.onTrailingTap = onTrailingTap
        self.onRequireLogin = onRequireLogin
        self.onReacted = onReacted
        self.onToast = onToast
        _likes = State(initialValue: initialLikes)
        _chicken = State(initialValue: initialChicken)
        _dislikes = State(initialValue: initialDislikes)
        _upvoted = State(initialValue: initialUpvoted)
        _chickened = State(initialValue: initialChickened)
        _disliked = State(initialValue: initialDisliked)
    }

    private var syncKey: String {
        "\(initialLikes)-\(initialChicken)-\(initialDislikes)-\(initialUpvoted)-\(initialChickened)-\(initialDisliked)"
    }

    private func isActive(_ kind: ReactionKind) -> Bool {
        switch kind {
        case .like:    return upvoted
        case .chicken: return chickened
        case .dislike: return disliked
        }
    }

    private func request(_ kind: ReactionKind) {
        guard isLoggedIn else {
            onRequireLogin?()
            return
        }
        if !isMainPost && commentID == nil {
            onToast("未找到该评论 ID，无法操作")
            return
        }
        // 点赞/鸡腿/点踩接口单向 add、不可取消：已操作再点
        // 直接 toast，不弹取消确认（收藏可取消，不走这里）。
        if isActive(kind) {
            onToast("已\(kind.title)，暂不支持取消")
            return
        }
        pendingKind = kind
    }

    var body: some View {
        HStack {
            // 点赞
            Button { request(.like) } label: {
                HStack(spacing: 4) {
                    if submittingKind == .like {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: upvoted ? "hand.thumbsup.fill" : "hand.thumbsup")
                    }
                    Text(verbatim: String(likes))
                }
                .foregroundColor(upvoted ? settings.accent : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(upvoted ? settings.accent.opacity(0.14) : Color.clear)
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(submittingKind != nil)

            Spacer()

            // 鸡腿
            Button { request(.chicken) } label: {
                HStack(spacing: 4) {
                    if submittingKind == .chicken {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Text("🍗")
                    }
                    Text(verbatim: String(chicken))
                }
                .foregroundColor(chickened ? settings.accent : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(chickened ? settings.accent.opacity(0.14) : Color.clear)
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(submittingKind != nil)

            Spacer()

            // 点踩
            Button { request(.dislike) } label: {
                HStack(spacing: 4) {
                    if submittingKind == .dislike {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    }
                    Text(verbatim: String(dislikes))
                }
                .foregroundColor(disliked ? .red : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(disliked ? Color.red.opacity(0.12) : Color.clear)
                .clipShape(Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(submittingKind != nil)

            if showFavorite, let onToggleFavorite {
                Spacer()
                Button(action: onToggleFavorite) {
                    HStack(spacing: 4) {
                        Image(systemName: favorited ? "star.fill" : "star")
                        Text(verbatim: String(favoriteCount))
                    }
                    .foregroundColor(favorited ? .orange : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(favorited ? Color.orange.opacity(0.14) : Color.clear)
                    .clipShape(Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(submittingKind != nil)
            }

            if let trailingLabel, let onTrailingTap {
                Spacer()
                Button(trailingLabel, action: onTrailingTap)
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }
        }
        .font(settings.font(fontSize))
        .padding(.vertical, 4)
        .onChange(of: syncKey) { _, _ in
            likes = initialLikes
            chicken = initialChicken
            dislikes = initialDislikes
            upvoted = initialUpvoted
            chickened = initialChickened
            disliked = initialDisliked
        }
        // 确认弹窗只用于首次 add（已操作在 request 里直接 toast）。
        .alert(
            pendingKind.map { $0.confirmTitle(isCancel: false) } ?? "",
            isPresented: Binding(
                get: { pendingKind != nil },
                set: { if !$0 { pendingKind = nil } }
            ),
            presenting: pendingKind
        ) { kind in
            Button("取消", role: .cancel) { pendingKind = nil }
            Button(
                "确认",
                role: kind == .dislike ? .destructive : nil
            ) {
                pendingKind = nil
                Task { await execute(kind, isCancel: false) }
            }
        } message: { kind in
            Text(kind.confirmMessage(target: targetLabel, isCancel: false))
        }
    }

    private func execute(_ kind: ReactionKind, isCancel: Bool) async {
        guard submittingKind == nil else { return }
        submittingKind = kind
        defer { submittingKind = nil }
        do {
            let current: Int?
            if isMainPost {
                current = try await ActionRepository().reactPost(
                    postID: postID,
                    mainCommentID: commentID,
                    kind: kind,
                    remove: isCancel
                )
            } else {
                guard let cid = commentID else {
                    onToast("未找到该评论 ID，无法操作")
                    return
                }
                current = try await ActionRepository().reactComment(
                    commentID: cid,
                    kind: kind,
                    postID: postID,
                    remove: isCancel
                )
            }
            let delta = isCancel ? -1 : 1
            switch kind {
            case .like:
                upvoted = !isCancel
                likes = current ?? max(0, likes + delta)
            case .chicken:
                chickened = !isCancel
                chicken = current ?? max(0, chicken + delta)
            case .dislike:
                disliked = !isCancel
                dislikes = current ?? max(0, dislikes + delta)
            }
            onReacted?(kind, isCancel, current)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onToast(kind.successToast(isCancel: isCancel))
        } catch {
            onToast("操作失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - 帖子打包导出为 A4 PDF
private struct ExportedPDFFile: Identifiable {
    let id = UUID()
    let url: URL
}

private enum PostPDFExporter {
    static func export(detail: PostDetail, comments: [CommentItem]) async throws -> URL {
        // 1. 预先并发拉取主楼与评论中的图片（复用 ImageLoader 缓存）
        func absolute(_ u: String) -> String {
            u.hasPrefix("http") ? u : (u.hasPrefix("//") ? "https:" + u : NSConfig.base + u)
        }
        /// 正文文本里的 Markdown 图片行 URL（折叠/Callout 内图片编码）。
        func markdownImageURLs(in text: String) -> [String] {
            text.components(separatedBy: "\n").compactMap { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("!["), let mid = t.range(of: "]("),
                      t.hasSuffix(")") else { return nil }
                let u = String(t[mid.upperBound..<t.index(before: t.endIndex)])
                    .trimmingCharacters(in: .whitespaces)
                return u.isEmpty ? nil : u
            }
        }
        func textWithoutMarkdownImages(_ text: String) -> String {
            text.components(separatedBy: "\n").filter { line in
                let t = line.trimmingCharacters(in: .whitespaces)
                return !(t.hasPrefix("![") && t.contains("](") && t.hasSuffix(")"))
            }.joined(separator: "\n")
        }
        var imageURLs = Set<String>()
        func collect(_ blocks: [ContentBlock]) {
            for b in blocks {
                if case .video = b.kind {
                    // PDF 里视频只印封面图，媒体地址不是图片不收集。
                    if !b.text.isEmpty { imageURLs.insert(absolute(b.text)) }
                } else if case .embed = b.kind {
                    // 嵌入视频地址不是图片，PDF 只印原视频链接（1.6）。
                } else if let u = b.imageURL {
                    imageURLs.insert(absolute(u))
                }
                // 折叠/Callout 正文里的图片以 Markdown 图片行编码，一并收集。
                switch b.kind {
                case .details, .callout:
                    for u in markdownImageURLs(in: b.text) { imageURLs.insert(absolute(u)) }
                case .tabs(let tabs):
                    for t in tabs { collect(t.blocks) }
                default:
                    break
                }
            }
        }
        collect(detail.blocks)
        for c in comments { collect(c.blocks) }
        var images: [String: UIImage] = [:]
        await withTaskGroup(of: (String, UIImage?).self) { group in
            for u in imageURLs {
                group.addTask { (u, await ImageLoader.shared.image(url: u, maxPixel: 1400)) }
            }
            for await (u, img) in group {
                if let img { images[u] = img }
            }
        }

        // 2. 渲染多页 A4 PDF（595.2 x 841.8 pt）
        let pageRect = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let margin: CGFloat = 40
        let contentW = pageRect.width - margin * 2
        let bottomLimit = pageRect.height - margin - 20

        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let data = renderer.pdfData { ctx in
            var pageNumber = 0
            var y: CGFloat = margin

            func beginNewPage() {
                if pageNumber > 0 {
                    drawFooter(pageNumber)
                }
                ctx.beginPage()
                pageNumber += 1
                y = margin
            }

            func drawFooter(_ num: Int) {
                let text = "NodeSeek #\(detail.id) · 第 \(num) 页" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 9.5),
                    .foregroundColor: UIColor.secondaryLabel
                ]
                let size = text.size(withAttributes: attrs)
                text.draw(at: CGPoint(x: (pageRect.width - size.width) / 2, y: pageRect.height - 26),
                          withAttributes: attrs)
            }

            func ensureSpace(_ needed: CGFloat) {
                if y + needed > bottomLimit {
                    beginNewPage()
                }
            }

            func drawText(_ text: String, font: UIFont, color: UIColor = .label,
                          indent: CGFloat = 0, spacingAfter: CGFloat = 8,
                          background: UIColor? = nil, leftBar: UIColor? = nil) {
                let trimmed = text
                    .replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                // 超长文本切块逐页绘制，避免整块溢出页面被截断。
                let approxCharsPerPage = max(400, Int((contentW / max(font.pointSize * 0.55, 1)) * ((bottomLimit - margin) / (font.pointSize + 5))))
                if trimmed.count > approxCharsPerPage {
                    var rest = trimmed[...]
                    while !rest.isEmpty {
                        let take = min(approxCharsPerPage, rest.count)
                        var end = rest.index(rest.startIndex, offsetBy: take)
                        if take < rest.count, let nl = rest[..<end].lastIndex(of: "\n"), rest.distance(from: rest.startIndex, to: nl) > take / 2 {
                            end = rest.index(after: nl)
                        }
                        drawText(String(rest[..<end]), font: font, color: color, indent: indent,
                                 spacingAfter: 2, background: background, leftBar: leftBar)
                        rest = rest[end...]
                    }
                    y += spacingAfter
                    return
                }
                let style = NSMutableParagraphStyle()
                style.lineSpacing = 4
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: color,
                    .paragraphStyle: style
                ]
                let maxW = contentW - indent - (background != nil ? 16 : 0) - (leftBar != nil ? 10 : 0)
                let attrStr = NSAttributedString(string: trimmed, attributes: attrs)
                let rect = attrStr.boundingRect(
                    with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let boxH = ceil(rect.height) + (background != nil ? 12 : 0)
                if boxH < bottomLimit - margin {
                    ensureSpace(boxH)
                } else if y > bottomLimit - 60 {
                    beginNewPage()
                }
                let startX = margin + indent
                if let bg = background {
                    let bgRect = CGRect(x: startX, y: y, width: contentW - indent, height: boxH)
                    let path = UIBezierPath(roundedRect: bgRect, cornerRadius: 6)
                    bg.setFill()
                    path.fill()
                }
                if let bar = leftBar {
                    let barRect = CGRect(x: startX, y: y + 2, width: 3, height: max(12, boxH - 4))
                    bar.setFill()
                    UIRectFill(barRect)
                }
                let textX = startX + (background != nil ? 8 : 0) + (leftBar != nil ? 10 : 0)
                let textY = y + (background != nil ? 6 : 0)
                attrStr.draw(with: CGRect(x: textX, y: textY, width: maxW, height: ceil(rect.height) + 4),
                             options: [.usesLineFragmentOrigin, .usesFontLeading],
                             context: nil)
                y += boxH + spacingAfter
            }

            func drawDivider(spacing: CGFloat = 12) {
                ensureSpace(spacing * 2 + 1)
                y += spacing * 0.5
                UIColor.separator.setFill()
                UIRectFill(CGRect(x: margin, y: y, width: contentW, height: 0.6))
                y += spacing
            }

            func drawImage(url rawU: String, sticker: Bool, indent: CGFloat) {
                guard let img = images[absolute(rawU)] else { return }
                let maxImgW = min(contentW - indent, sticker ? 65 : contentW - indent)
                let maxImgH: CGFloat = sticker ? 65 : 340
                let ratio = min(maxImgW / max(img.size.width, 1),
                                maxImgH / max(img.size.height, 1), 1)
                let drawW = max(24, img.size.width * ratio)
                let drawH = max(24, img.size.height * ratio)
                ensureSpace(drawH + 10)
                img.draw(in: CGRect(x: margin + indent, y: y, width: drawW, height: drawH))
                y += drawH + 10
            }

            func drawBlocks(_ blocks: [ContentBlock], indent: CGFloat = 0) {
                for b in blocks {
                    switch b.kind {
                    case .paragraph, .listItem, .taskItem:
                        drawText(b.text, font: .systemFont(ofSize: 12.5), indent: indent)
                    case .heading(let lvl):
                        drawText(b.text, font: .boldSystemFont(ofSize: lvl <= 2 ? 15.5 : 14),
                                 indent: indent, spacingAfter: 6)
                    case .code, .ansiCode, .table:
                        drawText(b.text, font: .monospacedSystemFont(ofSize: 10.5, weight: .regular),
                                 color: .label, indent: indent, spacingAfter: 8,
                                 background: UIColor.secondarySystemBackground)
                    case .quote:
                        drawText(b.text, font: .systemFont(ofSize: 12), color: .secondaryLabel,
                                 indent: indent, spacingAfter: 8, leftBar: .systemOrange)
                    case .callout(let meta):
                        // meta 形如 NOTE / NOTE- / NOTE+|自定义标题，PDF 只印标题。
                        let headParts = meta.split(separator: "|", maxSplits: 1).map(String.init)
                        var head = headParts.first ?? "NOTE"
                        if head.hasSuffix("+") || head.hasSuffix("-") { head.removeLast() }
                        let calloutTitle = headParts.count > 1 && !headParts[1].isEmpty
                            ? headParts[1] : head
                        drawText("[\(calloutTitle)] \(textWithoutMarkdownImages(b.text))",
                                 font: .systemFont(ofSize: 12),
                                 indent: indent, spacingAfter: 8,
                                 background: UIColor.systemOrange.withAlphaComponent(0.08),
                                 leftBar: .systemOrange)
                        for u in markdownImageURLs(in: b.text) {
                            drawImage(url: u, sticker: false, indent: indent)
                        }
                    case .details(let title):
                        drawText("\(title)\n\(textWithoutMarkdownImages(b.text))",
                                 font: .systemFont(ofSize: 12),
                                 color: .secondaryLabel, indent: indent, spacingAfter: 8,
                                 background: UIColor.secondarySystemBackground)
                        for u in markdownImageURLs(in: b.text) {
                            drawImage(url: u, sticker: false, indent: indent)
                        }
                    case .tabs(let tabs):
                        for tab in tabs {
                            drawText("【\(tab.title)】", font: .boldSystemFont(ofSize: 12),
                                     indent: indent, spacingAfter: 4)
                            drawBlocks(tab.blocks, indent: indent + 8)
                        }
                    case .divider:
                        drawDivider(spacing: 8)
                    case .image:
                        if let rawU = b.imageURL {
                            drawImage(url: rawU, sticker: b.sticker, indent: indent)
                        }
                    case .video:
                        if !b.text.isEmpty {
                            drawImage(url: b.text, sticker: b.sticker, indent: indent)
                        } else if let rawU = b.imageURL {
                            drawText("[动图 / 视频] \(absolute(rawU))",
                                     font: .systemFont(ofSize: 12),
                                     color: .secondaryLabel, indent: indent,
                                     spacingAfter: 8)
                        }
                    case .embed:
                        if let rawU = b.linkURL ?? b.imageURL {
                            let label = b.text.isEmpty ? "嵌入视频" : b.text
                            drawText("[\(label)] \(absolute(rawU))",
                                     font: .systemFont(ofSize: 12),
                                     color: .secondaryLabel, indent: indent,
                                     spacingAfter: 8)
                        }
                    case .vote(let voteID):
                        drawText("[投票] nsapp://vote?id=\(voteID)",
                                 font: .systemFont(ofSize: 12),
                                 color: .secondaryLabel, indent: indent,
                                 spacingAfter: 8)
                    }
                }
            }

            // 开始绘制第 1 页：标题 + 作者信息 + 链接 + 正文
            beginNewPage()
            drawText(detail.title, font: .boldSystemFont(ofSize: 19), spacingAfter: 6)
            drawText("作者：\(detail.author)   时间：\(detail.timeText)   原帖：\(NSConfig.base)/post-\(detail.id)-1",
                     font: .systemFont(ofSize: 10.5), color: .secondaryLabel, spacingAfter: 10)
            drawDivider(spacing: 10)
            drawBlocks(detail.blocks)

            // 绘制已加载的评论
            if !comments.isEmpty {
                drawDivider(spacing: 14)
                drawText("回复（已导出 \(comments.count) / 共 \(detail.totalComments) 条）",
                         font: .boldSystemFont(ofSize: 14), color: .secondaryLabel, spacingAfter: 12)
                for c in comments {
                    ensureSpace(44)
                    drawText("#\(c.floor)  \(c.author)\(c.isOP ? " [楼主]" : "")  ·  \(c.timeText)",
                             font: .boldSystemFont(ofSize: 11.5), color: .secondaryLabel, spacingAfter: 4)
                    drawBlocks(c.blocks, indent: 8)
                    drawDivider(spacing: 8)
                }
            }

            drawFooter(pageNumber)
        }

        // 3. 写入临时文件供 ShareSheet 导出/保存
        let safeTitle = detail.title
            .replacingOccurrences(of: "[/:*?\"<>|\\n\\r]", with: "_", options: .regularExpression)
            .prefix(36)
        let fileName = "NodeSeek-\(detail.id)-\(safeTitle.isEmpty ? "post" : String(safeTitle)).pdf"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try data.write(to: outURL, options: .atomic)
        return outURL
    }
}

// MARK: - 关注 / 屏蔽快捷图标按钮
/// 帖子主楼与评论区通用「+ / ✓ 关注」与「⊘ 屏蔽」圆形图标按钮
/// （与用户名同行靠右平齐）。未关注 + 跟随主题色，已关注 ✓
/// 翡翠绿高亮；屏蔽浅灰、已屏蔽标红。
struct AuthorQuickActionButtons: View {
    let uid: Int?
    let name: String
    let isFollowed: Bool
    let isBlocked: Bool
    let busy: Bool
    var onFollowTap: () -> Void
    var onBlockTap: () -> Void

    @EnvironmentObject var settings: AppSettings

    /// 已关注「✓」独立高亮色：翡翠绿 #10B981
    private static let followedGreen = Color(red: 16/255, green: 185/255, blue: 129/255)

    var body: some View {
        let followColor = isFollowed ? Self.followedGreen : settings.accent
        HStack(spacing: 6) {
            if uid != nil {
                Button(action: onFollowTap) {
                    Image(systemName: isFollowed ? "checkmark" : "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(followColor)
                        .frame(width: 24, height: 24)
                        .background(followColor.opacity(isFollowed ? 0.16 : 0.14), in: Circle())
                        .overlay(Circle().stroke(followColor.opacity(isFollowed ? 0.44 : 0.36), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel(isFollowed ? "取消关注 \(name)" : "关注 \(name)")
            }

            Button(action: onBlockTap) {
                Image(systemName: "nosign")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isBlocked ? .red : .secondary)
                    .frame(width: 24, height: 24)
                    .background((isBlocked ? Color.red : Color.secondary).opacity(0.12), in: Circle())
                    .overlay(Circle().stroke((isBlocked ? Color.red : Color.secondary).opacity(isBlocked ? 0.45 : 0.22), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isBlocked ? "解除屏蔽 \(name)" : "屏蔽 \(name)")
        }
    }
}
