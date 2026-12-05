import Foundation
import SwiftUI
import UIKit
import WebKit
import AVFoundation

@MainActor
final class AppState: ObservableObject {
    @Published var isLoggedIn = false
    @Published var accountId: String = ""
    @Published var showLogin = false
    @Published var showVerification = false
    @Published var busy = false
    @Published var message: String = ""
    @Published var roundNumber = 0

    let store = LocalStore()
    let api = API115.shared
    @Published var cells: [CellController] = (0..<12).map { CellController(index: $0) }
    @Published var focusIndex: Int? = nil
    private var lastAudioIndex = 0
    @Published var sameFolder: (cid: String, path: String)? = nil
    @Published var favoritePlayFolderId: String? = nil

    var usedPickcodes: Set<String> = []
    var failedPickcodes: Set<String> = []
    /// 本轮候选池（脚本 session.availableItems）：新一轮时抽样建池，换一批/换一个优先消费池
    var roundPool: [VideoItem] = []
    /// 本轮建池总量（状态行「剩余X/池Y」的 Y）
    var roundPoolTotal = 0
    private var countCache: [String: Int] = [:]
    private var pendingRetry: (() async -> Void)?
    /// v1.2.10：willResignActive 观察者 token（init 注册一次，deinit 注销，防重复注册）
    private var willResignObserver: NSObjectProtocol?
    /// v1.2.10：本轮切出是否已在 willResignActive 阶段发出拼图 start
    /// （已发出则 scenePhase .inactive 不再重复调起、也不退单格兜底抢跑；回 active 时复位）
    private var compositeStartAttemptedThisCycle = false
    /// v1.2.11：各格 timeControlStatus 观察（拼图 PiP 后台对账的「任意格转 paused」触发点）
    private var cellStatusObservers: [NSKeyValueObservation] = []

    var settings: PlayerSettings { store.data.settings }
    var visibleCells: [CellController] { Array(cells.prefix(settings.cellCount)) }

    init() {
        for cell in cells {
            cell.onEnded = { [weak self] c in Task { await self?.handleEnded(c) } }
            cell.onFailed = { [weak self] c, msg in Task { await self?.handleFailed(c, msg) } }
            // v1.2.7：单格 PiP 停止即对账恢复（不等 scenePhase 回 active）
            cell.onPipStopped = { [weak self] in
                Task { @MainActor in
                    DiagLog.log("单格 PiP didStop 触发对账：立即检查各格播放恢复")
                    self?.reconcilePlaybackOnForeground()
                }
            }
        }
        // v1.2.9：拼图 PiP 停止同样立即对账恢复（与单格路同一口径）
        CompositePipEngine.shared.onPipStopped = { [weak self] in
            Task { @MainActor in
                DiagLog.log("拼图 PiP didStop 触发对账：立即检查各格播放恢复")
                self?.reconcilePlaybackOnForeground()
            }
        }
        // v1.2.11：拼图 PiP 一启动立刻跑后台对账（源播放器进后台会被系统暂停，意图在播的格当场拉回）
        CompositePipEngine.shared.onPipStarted = { [weak self] in
            Task { @MainActor in self?.reconcilePlaybackWhileCompositePipActive(source: "didStart") }
        }
        // v1.2.11：任意格播放状态变为 paused 的观察点——拼图 PiP active 期间任一格被系统
        // 暂停都立刻跑后台对账拉回（用户手动暂停的格意图为暂停，对账会跳过，不会误恢复）
        for cell in cells {
            let obs = cell.player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
                guard p.timeControlStatus == .paused else { return }
                Task { @MainActor in self?.reconcilePlaybackWhileCompositePipActive(source: "格转paused") }
            }
            cellStatusObservers.append(obs)
        }
        // v1.2.11：拼图 PiP 窗口的播放/暂停同步到全部格的意图与执行（运输键语义；
        // v1.2.9 只转发焦点格，其他格意图没同步，暂停判定与对账口径对不齐）：
        // true → 全部格 play() 且意图清为在播；false → 全部格 pause() 且意图记暂停，
        // 回前台/后台对账都不会把用户在 PiP 里按的暂停误恢复
        CompositePipEngine.shared.onPipSetPlaying = { [weak self] playing in
            Task { @MainActor in
                guard let self else { return }
                for cell in self.visibleCells where cell.item != nil {
                    if playing { cell.player.play(); cell.isPausedByUser = false }
                    else { cell.player.pause(); cell.isPausedByUser = true }
                }
                DiagLog.log("拼图 PiP setPlaying(\(playing)) 已同步全部格：\(playing ? "全部 play()、意图=在播" : "全部 pause()、意图=暂停")")
            }
        }
        // v1.2.10：拼图 PiP 主动调起改挂 willResignActive——样本缓冲型内容源要求 start 时
        // 场景仍 ForegroundActive（v1.2.9 真机日志实证的 -1001 根因），该通知回调是
        // 场景转 ForegroundInactive 前的最后时刻。init 只跑一次、注册一次；deinit 注销。
        willResignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWillResignActiveForCompositePip() }
        }
    }

    deinit {
        if let willResignObserver { NotificationCenter.default.removeObserver(willResignObserver) }
    }

    /// v1.2.10：willResignActive 回调（场景仍 ForegroundActive）：当前路由为拼图模式+拼图档、
    /// 总开关开、拼图控制器已建且 possible 且未 active 时，立即同步调起拼图 PiP。
    /// 其余路由（单格档/放大态/格数不足）不在这里动——单格路仍走 scenePhase .inactive 调起
    /// （播放器层型不受 ForegroundActive 限制，已实证能成）。
    private func handleWillResignActiveForCompositePip() {
        let engine = CompositePipEngine.shared
        guard settings.pipEnabled else {
            DiagLog.log("willResignActive：pipEnabled=false，不调起拼图 PiP")
            return
        }
        guard compositePipApplicable else {
            DiagLog.log("willResignActive：当前非拼图路由（单格路在 .inactive 调起），不调起拼图 PiP")
            return
        }
        if engine.pipActive {
            DiagLog.log("willResignActive：拼图 PiP 已 active，不重复调起")
            compositeStartAttemptedThisCycle = true
            return
        }
        DiagLog.log("willResignActive：场景仍 ForegroundActive，立即调起拼图 PiP（possible=\(engine.pipPossible)）")
        if engine.startPip() {
            compositeStartAttemptedThisCycle = true
        } else {
            // 控制器未建/possible=false：本次没发出拼图 start，留给 .inactive 阶段退单格兜底
            DiagLog.log("willResignActive：拼图 start 未发出（控制器未建/possible=false），待 .inactive 退单格兜底")
        }
    }

    // MARK: 登录
    func checkLogin() async {
        guard CookieVault.shared.hasLoginCookies else { isLoggedIn = false; return }
        do {
            let uid = try await api.resolveAccountId()
            accountId = uid
            store.load(accountId: uid)
            isLoggedIn = true
            applyLayoutSettings()
        } catch {
            isLoggedIn = false
        }
    }
    func logout() {
        CookieVault.shared.clear()
        WKCookieCleaner.clearAll()
        isLoggedIn = false
        accountId = ""
        CompositePipEngine.shared.teardown()
        for c in cells { c.stop() }
    }

    func applyLayoutSettings() {
        let count = settings.cellCount
        for (i, cell) in cells.enumerated() {
            cell.isMain = (settings.layoutMode != .grid && i == 0) || (settings.layoutMode == .mainDual && i < 2)
            if i >= count { cell.stop() }
        }
        updateAudio()
        objectWillChange.send()
    }
    func updateSettings(_ mutate: (inout PlayerSettings) -> Void) {
        var s = store.data.settings
        let oldPipEnabled = s.pipEnabled, oldPipMode = s.pipMode
        mutate(&s)
        // 归一化（脚本 normalizePlayerSettings）
        if ![2, 4, 6, 9, 12].contains(s.layoutCount) { s.layoutCount = 4 }
        s.dualSmallCount = max(1, min(7, s.dualSmallCount))
        store.data.settings = s
        store.save()
        if s.pipEnabled != oldPipEnabled || s.pipMode != oldPipMode {
            DiagLog.log("设置变更：pipEnabled \(oldPipEnabled)→\(s.pipEnabled)，pipMode \(oldPipMode.rawValue)→\(s.pipMode.rawValue)")
        }
        applyLayoutSettings()
    }
    /// 只有一路出声：audioSourceIndex 指定格，否则焦点格，否则第一格
    func updateAudio() {
        let audioIdx: Int
        if settings.audioSourceIndex >= 0 && settings.audioSourceIndex < settings.cellCount {
            audioIdx = settings.audioSourceIndex
        } else if let f = focusIndex {
            audioIdx = f
        } else { audioIdx = 0 }
        for (i, cell) in visibleCells.enumerated() { cell.setMuted(i != audioIdx) }
        lastAudioIndex = audioIdx
        updatePipRouting(audioIdx: audioIdx)
    }
    /// 自动画中画目标格下标（全局只给一格开 canStart）：优先出声格（有内容时），
    /// 否则主格中正在播的格，再否则任意正在播的格。总开关关时无目标。
    /// canStart 标记（updatePipAutoTarget）与拼图模式下哪格渲染自身画面层（Views_Player）共用这一口径。
    private func computePipTargetIndex(audioIdx: Int) -> Int? {
        guard settings.pipEnabled else { return nil }
        if visibleCells.indices.contains(audioIdx), visibleCells[audioIdx].item != nil {
            return audioIdx
        }
        if let i = visibleCells.firstIndex(where: { $0.isMain && $0.item != nil && $0.isPlayingNow }) {
            return i
        }
        if let i = visibleCells.firstIndex(where: { $0.item != nil && $0.isPlayingNow }) {
            return i
        }
        return nil
    }
    /// 当前自动画中画目标格下标（以最近一次出声格为准）
    var pipTargetIndex: Int? { computePipTargetIndex(audioIdx: lastAudioIndex) }
    /// 当前自动画中画目标格（单格路时各格菜单的画中画按钮作用于本格，此访问器备路由外引用）
    var pipTargetCell: CellController? {
        guard let i = pipTargetIndex, visibleCells.indices.contains(i) else { return nil }
        return visibleCells[i]
    }
    /// 拼图 PiP 状态（格子菜单按钮读：possible/active）与启停入口（v1.2.9）
    var compositePipPossible: Bool { CompositePipEngine.shared.pipPossible }
    var compositePipActiveNow: Bool { CompositePipEngine.shared.pipActive }
    func toggleCompositePip() { CompositePipEngine.shared.togglePip() }
    /// 自动画中画目标维护：拼图路由（拼图模式+拼图档）时自动目标是拼图控制器——
    /// 各单格 canStart 全关、拼图引擎开；其余情况（单格档/放大态/格数不足）走单格路：
    /// 只给目标格开 canStart，其余 false（单格控制器全程常驻，只切标记不销毁）
    private func updatePipAutoTarget(audioIdx: Int) {
        if compositePipApplicable {
            for cell in visibleCells { cell.setPipAutoStart(false) }
            CompositePipEngine.shared.setPipAutoStart(true)
            return
        }
        CompositePipEngine.shared.setPipAutoStart(false)
        let target = computePipTargetIndex(audioIdx: audioIdx)
        for (i, cell) in visibleCells.enumerated() { cell.setPipAutoStart(i == target) }
    }

    // MARK: 画中画路由（v1.2.9：拼图 PiP 按调研清单回归——拼图模式+拼图档走拼图控制器，
    // 单格档与放大态走 v1.2.7 的目标格单格路；单格控制器仍全程常驻、didStop/回前台对账不变）
    /// 拼图适用条件：总开关开 + 拼图档 + 非放大态 + 有内容的格 ≥2（不足 2 格退化为各格原生画面 + 单格路）
    var compositePipApplicable: Bool {
        settings.pipEnabled && settings.pipMode == .mosaic && focusIndex == nil
            && visibleCells.filter { $0.item != nil }.count >= 2
    }
    private func updatePipRouting(audioIdx: Int) {
        let engine = CompositePipEngine.shared
        let contentCount = visibleCells.filter { $0.item != nil }.count
        let routeCtx = "pipEnabled=\(settings.pipEnabled) mode=\(settings.pipMode.rawValue) 内容格=\(contentCount) 放大态=\(focusIndex != nil)"
        if compositePipApplicable {
            DiagLog.log("PiP 路由：走拼图（渲染+拼图 PiP）\(routeCtx)")
            let (canvas, slots) = compositeLayout()
            engine.configure(slots: slots, canvas: canvas)
            // 播放委托的焦点 = 出声格（与单格路目标格同一口径）；v1.2.11 登记整格，
            // 暂停判定要读该格的播放意图 isPausedByUser（见 CompositePip 播放委托改判）
            if visibleCells.indices.contains(audioIdx) { engine.setFocusCell(visibleCells[audioIdx]) }
        } else {
            let decision: String
            if !settings.pipEnabled { decision = "全关（总开关关）" }
            else if settings.pipMode == .mosaic && focusIndex != nil { decision = "单格（放大态退化）" }
            else if settings.pipMode == .mosaic { decision = "单格（拼图内容格不足2）" }
            else { decision = "单格" }
            DiagLog.log("PiP 路由：\(decision) \(routeCtx)")
            engine.teardown()
        }
        updatePipAutoTarget(audioIdx: audioIdx)
    }
    /// 拼图画布与槽位：几何与播放页横屏布局一致（画布恒横屏）；≤4 格 720p，更多 1080p
    private func compositeLayout() -> (canvas: CGSize, slots: [(player: AVPlayer, rect: CGRect)]) {
        let cells = visibleCells
        let canvas: CGSize = cells.count <= 4 ? CGSize(width: 1280, height: 720) : CGSize(width: 1920, height: 1080)
        let W = canvas.width, H = canvas.height
        let gap: CGFloat = 4
        func slot(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: x + gap / 2, y: y + gap / 2, width: max(1, w - gap), height: max(1, h - gap))
        }
        var rects: [CGRect] = []
        switch settings.layoutMode {
        case .grid:
            let dims: (Int, Int)
            switch cells.count {
            case 2: dims = (2, 1); case 4: dims = (2, 2); case 6: dims = (3, 2)
            case 9: dims = (3, 3); case 12: dims = (4, 3); default: dims = (2, 2)
            }
            let cw = W / CGFloat(dims.0), ch = H / CGFloat(dims.1)
            for i in 0..<cells.count { rects.append(slot(CGFloat(i % dims.0) * cw, CGFloat(i / dims.0) * ch, cw, ch)) }
        case .main2, .main5:
            let smallCount = settings.layoutMode == .main2 ? 2 : 5
            let mainW = W * 0.66
            rects.append(slot(0, 0, mainW, H))
            let sh = H / CGFloat(smallCount)
            for i in 0..<smallCount { rects.append(slot(mainW, CGFloat(i) * sh, W - mainW, sh)) }
        case .mainDual:
            let leftW = W * 0.68
            rects.append(slot(0, 0, leftW, H / 2))
            rects.append(slot(0, H / 2, leftW, H / 2))
            let n = max(1, cells.count - 2)
            let sh = H / CGFloat(n)
            for i in 0..<n { rects.append(slot(leftW, CGFloat(i) * sh, W - leftW, sh)) }
        }
        var slots: [(player: AVPlayer, rect: CGRect)] = []
        for (i, cell) in cells.enumerated() where cell.item != nil {
            if i < rects.count { slots.append((player: cell.player, rect: rects[i])) }
        }
        return (canvas, slots)
    }
    /// 单格 PiP 启动（单格档主动调起 + 拼图调起发不出时的兜底共用）：出声格 → 焦点格 → 正在播的格 →
    /// 任意有内容格，逐个试直接 start。目标即出声/焦点格的常驻单格控制器（v1.2.7 已验证路径）。
    func startSinglePipFallback(reason: String) {
        var order: [Int] = []
        if visibleCells.indices.contains(lastAudioIndex) { order.append(lastAudioIndex) }
        if let f = focusIndex, visibleCells.indices.contains(f), !order.contains(f) { order.append(f) }
        for (i, c) in visibleCells.enumerated() where c.item != nil && c.isPlayingNow && !order.contains(i) { order.append(i) }
        for (i, c) in visibleCells.enumerated() where c.item != nil && !order.contains(i) { order.append(i) }
        for i in order {
            DiagLog.log("PiP 兜底[\(reason)]：试单格#\(i) possible=\(visibleCells[i].isPipPossible)")
            if visibleCells[i].startPip() { return }
        }
        DiagLog.log("PiP 兜底[\(reason)]：所有候选格都未能启动单格 PiP")
    }
    private func tcsText(_ player: AVPlayer?) -> String {
        guard let player else { return "无" }
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        @unknown default: return "unknown"
        }
    }
    /// scenePhase 变化（ContentView 转发）：每次先记全决策上下文；
    /// 单格路自 v1.2.2 起调起时机在 → inactive（上滑切出正经过这一拍，播放器层型不受场景态限制）；
    /// 拼图路自 v1.2.10 起改走 willResignActive（见 handleWillResignActiveForCompositePip）——
    /// 样本缓冲型内容源在 .inactive 态调起必被系统以 activationState 非 ForegroundActive 拒。
    /// 已 active 的不重复调；startPictureInPicture 对已启动/启动中的控制器是幂等无操作，与系统自动标记重复触发无害（日志观察）。
    func handleScenePhase(_ phase: ScenePhase) {
        let engine = CompositePipEngine.shared
        let anySingleActive = visibleCells.contains { $0.isPipActive }
        let focusIdx = visibleCells.indices.contains(lastAudioIndex) ? lastAudioIndex : (focusIndex ?? 0)
        let focusPlayer = visibleCells.indices.contains(focusIdx) ? visibleCells[focusIdx].player : nil
        let route = !settings.pipEnabled ? "全关" : (compositePipApplicable ? "拼图" : "单格")
        DiagLog.log("handleScenePhase：phase=\(phase) 路由=\(route) pipEnabled=\(settings.pipEnabled) 拼图possible=\(engine.pipPossible) 拼图active=\(engine.pipActive) 单格active=\(anySingleActive) 焦点格#\(focusIdx) rate=\(focusPlayer?.rate ?? -1) timeControlStatus=\(tcsText(focusPlayer))")
        guard phase == .inactive else {
            if phase == .background {
                DiagLog.log("handleScenePhase：phase=background 不再主动调起（单格调起时机为 inactive、拼图为 willResignActive），跳过")
                // v1.2.11：拼图 PiP 已 active 时进 background 正是源播放器被系统暂停的高发点，立刻跑后台对账拉回
                if engine.pipActive { reconcilePlaybackWhileCompositePipActive(source: "scenePhase-background") }
            } else if phase == .active {
                compositeStartAttemptedThisCycle = false
                reconcilePlaybackOnForeground()
            }
            return
        }
        guard settings.pipEnabled else {
            DiagLog.log("handleScenePhase：pipEnabled=false，跳过主动调起")
            return
        }
        if anySingleActive || engine.pipActive {
            DiagLog.log("handleScenePhase：已有 PiP active，跳过主动调起（防重复调起）")
            return
        }
        if compositePipApplicable {
            // v1.2.10：拼图不在 .inactive 调起（场景已 ForegroundInactive，样本缓冲型必被拒）——
            // 调起已改走 willResignActive。此处只处理 willResignActive 没发出拼图 start 的情况：
            // 已发出则什么都不做（防与启动中的拼图抢跑）；没发出（控制器未建/possible=false）
            // 才退单格兜底（单格是播放器层型，在 .inactive 调起合法）。
            if compositeStartAttemptedThisCycle {
                DiagLog.log("handleScenePhase：拼图已在 willResignActive 阶段调起（当时场景 ForegroundActive），.inactive 不再重复调起")
            } else {
                DiagLog.log("handleScenePhase：拼图调起已改走 willResignActive，本次未发出拼图 start，.inactive 退单格兜底")
                startSinglePipFallback(reason: "拼图未调起退单格")
                DiagLog.log("handleScenePhase：兜底后 单格active=\(visibleCells.contains { $0.isPipActive })")
            }
            compositeStartAttemptedThisCycle = false
            return
        }
        // 单格档/放大态：调起目标格（出声/焦点格）的常驻单格控制器
        DiagLog.log("handleScenePhase：主动调起前（单格）路由=\(route)")
        startSinglePipFallback(reason: "inactive主动调起")
        DiagLog.log("handleScenePhase：主动调起后（单格）单格active=\(visibleCells.contains { $0.isPipActive })")
    }
    /// 播放对账（v1.2.5 起，v1.2.7 复用到 PiP didStop）：切出去时被误暂停的格子自动恢复播放。
    /// scenePhase 回 active 时跑；单格 PiP 的 didStop 回调里也立刻跑同一份，不等回前台。
    private func reconcilePlaybackOnForeground() {
        reconcilePlayback(prefix: "回前台对账")
    }
    /// 拼图 PiP 后台对账入口（v1.2.11）：拼图 PiP active 期间专用，与回前台对账共用同一份
    /// 实现（reconcilePlayback），仅入口条件与日志口径不同。v1.2.10 真机实证：didStart 后
    /// 0.14 秒焦点格即被系统暂停、画面冻住——PiP 还开着时就得把意图在播的格当场拉回。
    /// 触发点：拼图 delegate didStart、scenePhase 进 background（PiP active 时）、任意格转 paused。
    private func reconcilePlaybackWhileCompositePipActive(source: String) {
        guard CompositePipEngine.shared.pipActive else { return }
        DiagLog.log("后台对账[\(source)]：拼图 PiP active，检查各格播放恢复")
        reconcilePlayback(prefix: "后台对账恢复")
    }
    /// 对账实现（回前台对账与拼图 PiP 后台对账共用）：只动「用户意图在播
    /// （isPausedByUser=false，即 CellController 现有播放状态）但 player 实际已暂停
    /// （rate=0 且 timeControlStatus=.paused）」的格；用户手动暂停的格（意图为暂停）不碰，缓冲中（waiting）的格不碰。
    private func reconcilePlayback(prefix: String) {
        for cell in visibleCells where cell.item != nil {
            guard !cell.isPausedByUser else { continue }
            let p = cell.player
            if p.rate == 0 && p.timeControlStatus == .paused {
                DiagLog.log("\(prefix)：格#\(cell.index) 意图在播但 player 已暂停（rate=0 timeControlStatus=paused），自动 play() 恢复")
                p.play()
            }
        }
    }
    func setAudioSource(_ index: Int) {
        updateSettings { $0.audioSourceIndex = ($0.audioSourceIndex == index) ? -1 : index }
        updateAudio()
    }

    // MARK: 随机引擎（对应脚本随机探索：随机 offset 取样 + 本地筛选重试）
    private func sampleOne(filters: ExploreFilters, excluding: Set<String> = []) async throws -> VideoItem? {
        let terms = filters.includeTerms
        for _ in 0..<40 {
            let item: VideoItem?
            if let sf = sameFolder {
                item = try await sampleFrom(cid: sf.cid, recursive: false, filters: filters, terms: terms)
            } else if filters.favoritesOnly {
                return sampleFromFavorites(filters: filters, excluding: excluding)
            } else if filters.sourceMode == "folders" {
                guard let folder = filters.folders.randomElement() else { return nil }
                item = try await sampleFrom(cid: folder.cid, recursive: folder.recursive, filters: filters, terms: terms)
            } else {
                item = try await sampleFrom(cid: "0", recursive: true, filters: filters, terms: terms)
            }
            guard let it = item else { continue }
            let pc = it.pickcode.lowercased()
            guard !pc.isEmpty, !usedPickcodes.contains(pc), !failedPickcodes.contains(pc), !excluding.contains(pc) else { continue }
            guard !store.excludedPickcodes.contains(pc), !store.dislikedPickcodes.contains(pc) else { continue }
            if filters.favoritesOnly && !store.favoritePickcodes.contains(pc) { continue }
            guard filters.passesLocal(it) else { continue }
            return it
        }
        return nil
    }
    private func sampleFromFavorites(filters: ExploreFilters, excluding: Set<String> = []) -> VideoItem? {
        let favs = store.data.preferences.values.filter { $0.favorite }
        let candidates = favs.shuffled()
        for pref in candidates {
            guard !usedPickcodes.contains(pref.pickcode), !failedPickcodes.contains(pref.pickcode), !excluding.contains(pref.pickcode.lowercased()) else { continue }
            guard let snap = pref.snapshot, let item = snap.toVideoItem(pickcode: pref.pickcode) else { continue }
            if filters.passesLocal(item) { return item }
        }
        return nil
    }
    private func sampleFrom(cid: String, recursive: Bool, filters: ExploreFilters, terms: [String]) async throws -> VideoItem? {
        if let term = terms.randomElement(), sameFolder == nil {
            let key = "search|\(cid)|\(term)"
            if countCache[key] == nil {
                let probe = try await api.readSearchedVideo(keyword: term, cid: cid, offset: 0, recursive: recursive, filters: filters)
                countCache[key] = probe.count
            }
            guard let count = countCache[key], count > 0 else { return nil }
            let offset = Int.random(in: 0..<count)
            let r = try await api.readSearchedVideo(keyword: term, cid: cid, offset: offset, recursive: recursive, filters: filters)
            return r.item
        }
        let key = "dir|\(cid)|\(recursive)"
        if countCache[key] == nil {
            let probe = try await api.readRandomVideo(cid: cid, offset: 0, recursive: recursive, filters: filters)
            countCache[key] = probe.count
        }
        guard let count = countCache[key], count > 0 else { return nil }
        let offset = Int.random(in: 0..<count)
        let r = try await api.readRandomVideo(cid: cid, offset: offset, recursive: recursive, filters: filters)
        if r.count != count { countCache[key] = r.count }
        return r.item
    }

    func loadCell(_ cell: CellController, with item: VideoItem) async {
        cell.isLoading = true
        cell.status = "取流中…"
        do {
            let variants = try await api.fetchVariants(pickcode: item.pickcode)
            let isMainCell = cell.isMain
            guard let pick = API115.pickVariant(variants, isMain: isMainCell, cellCount: settings.cellCount) else {
                throw APIError.api("无可用画质档")
            }
            usedPickcodes.insert(item.pickcode.lowercased())
            cell.load(item: item, variants: variants, variant: pick, autoplay: true)
            updateAudio()
        } catch let e as APIError where e.isVerification {
            cell.status = "等待完成115验证后继续取流"
            pendingRetry = { [weak self] in await self?.loadCell(cell, with: item) }
            showVerification = true
        } catch {
            failedPickcodes.insert(item.pickcode.lowercased())
            cell.status = "取流失败：\(error.localizedDescription)"
            cell.isLoading = false
        }
        cell.isLoading = false
    }

    /// 建池：多次抽样去重攒出本轮候选池。目标量够装填+换几批即可（格数的 3 倍、至少 12），不狂发请求；
    /// 锁定格当前在播的条目不入池（脚本同口径）
    private func buildPool(filters: ExploreFilters) async throws {
        let target = max(settings.cellCount * 3, 12)
        var seen = Set<String>()
        for cell in visibleCells where cell.isLocked {
            if let pc = cell.item?.pickcode.lowercased() { seen.insert(pc) }
        }
        var nilStreak = 0
        while roundPool.count < target && nilStreak < 2 {
            if let item = try await sampleOne(filters: filters, excluding: seen) {
                seen.insert(item.pickcode.lowercased())
                roundPool.append(item)
                nilStreak = 0
            } else { nilStreak += 1 }
        }
        roundPool.shuffle()
        roundPoolTotal = roundPool.count
    }
    /// 从池头取一条：跳过建池后状态已变化的（已播/已失败/新被排除或不喜欢）
    private func popPool() -> VideoItem? {
        while let item = roundPool.first {
            roundPool.removeFirst()
            let pc = item.pickcode.lowercased()
            if usedPickcodes.contains(pc) || failedPickcodes.contains(pc) || store.excludedPickcodes.contains(pc) || store.dislikedPickcodes.contains(pc) { continue }
            return item
        }
        return nil
    }
    private func refreshRoundStatus() {
        if roundNumber > 0 { message = "第 \(roundNumber) 轮 · 剩余 \(roundPool.count)/池 \(roundPoolTotal)" }
    }

    /// 新一轮（脚本 newRoundButton）：清本轮跳过集与已播记录、roundNumber+1、重新抽取建池，再装填未锁定格
    /// （replaceCount=0 装全部未锁定格，否则装前 N 格，其余留池）
    func startExplore() async {
        if let err = settings.filters.validationError() { message = err; return }
        busy = true
        defer { busy = false }
        roundNumber += 1
        failedPickcodes = []
        usedPickcodes = []
        roundPool = []
        roundPoolTotal = 0
        let filters = settings.filters
        do {
            try await buildPool(filters: filters)
        } catch let e as APIError where e.isVerification {
            pendingRetry = { [weak self] in await self?.startExplore() }
            showVerification = true
            return
        } catch {
            message = "读取失败：\(error.localizedDescription)"
            return
        }
        let targets = visibleCells.filter { !$0.isLocked }
        let limited: [CellController]
        if filters.replaceCount > 0 { limited = Array(targets.prefix(filters.replaceCount)) } else { limited = targets }
        for cell in limited {
            if let item = popPool() {
                await loadCell(cell, with: item)
            } else {
                cell.status = "本轮没有更多可用候选，请开启新一轮"
            }
        }
        if filters.sourceMode == "folders" {
            for f in filters.folders { store.recordRecent(cid: f.cid, name: f.name, path: f.path, recursive: f.recursive) }
        }
        refreshRoundStatus()
    }
    /// 换一批（脚本 swapAllButton）：只消费本轮候选池换未锁定格（空窗优先），不发新抽取；池空给脚本同款提示
    func swapAll() async {
        if roundNumber == 0 { await startExplore(); return }   // 还没开过轮：等同新一轮
        if let err = settings.filters.validationError() { message = err; return }
        busy = true
        defer { busy = false }
        let targets = visibleCells.filter { !$0.isLocked }
        let limited: [CellController]
        if settings.filters.replaceCount > 0 { limited = Array(targets.prefix(settings.filters.replaceCount)) } else { limited = targets }
        guard !limited.isEmpty else { message = "当前布局没有可换片的未锁定窗口"; return }
        let ordered = limited.filter { $0.item == nil } + limited.filter { $0.item != nil }
        var replaced = 0
        for cell in ordered {
            if let item = popPool() {
                await loadCell(cell, with: item)
                replaced += 1
            } else if cell.item == nil {
                cell.status = "本轮没有更多可用候选，请开启新一轮"
            }
        }
        if replaced == 0 && roundPool.isEmpty {
            message = "本轮没有更多可用候选，请开启新一轮"
        } else {
            refreshRoundStatus()
        }
    }
    func replaceCell(_ cell: CellController) async {
        guard !cell.isLocked else { return }
        // 优先消费本轮候选池；池空才现抽（脚本是回源补池，我们以单条现抽兜底，格子不空转）
        if let item = popPool() {
            await loadCell(cell, with: item)
            refreshRoundStatus()
            return
        }
        do {
            if let item = try await sampleOne(filters: settings.filters) {
                await loadCell(cell, with: item)
            } else { cell.status = "没有符合筛选的候选" }
        } catch let e as APIError where e.isVerification {
            pendingRetry = { [weak self] in await self?.replaceCell(cell) }
            showVerification = true
        } catch { cell.status = "读取失败：\(error.localizedDescription)" }
    }
    /// 单格「下一个」（脚本 cell-next 按钮 → swapCell）：锁定格不换片，给脚本同款提示；
    /// 未锁定走现有 replaceCell 换源——优先消费本轮候选池（collectNextItem 口径），
    /// 同目录模式下池与现抽兜底都来自当前目录（sampleOne 的 sameFolder 分支），换完自动播。
    /// 播完自动连播（videoEndMode=next）走的是同一条 replaceCell 路径。
    func nextCell(_ cell: CellController) async {
        if cell.isLocked {
            message = "该窗口已锁定，请先解锁再换片"
            return
        }
        await replaceCell(cell)
    }
    func playSingle(_ item: VideoItem) async {
        // 浏览/收藏点播：放进第一格，其余格继续随机补齐（脚本收藏播放同理）
        if let first = visibleCells.first { await loadCell(first, with: item) }
    }
    func playFromFavoriteFolder(_ folderId: String) async {
        favoritePlayFolderId = folderId
        let items = store.folderItems(folderId)
        var pool: [VideoItem] = []
        for entry in items {
            if let snap = entry.snapshot, let v = snap.toVideoItem(pickcode: entry.pickcode) { pool.append(v) }
            else if let pref = store.preference(entry.pickcode), let snap = pref.snapshot, let v = snap.toVideoItem(pickcode: entry.pickcode) { pool.append(v) }
        }
        pool.shuffle()
        guard !pool.isEmpty else { message = "该收藏夹没有可播放的条目（缺少快照信息）"; return }
        roundNumber += 1
        for (i, cell) in visibleCells.enumerated() {
            if cell.isLocked { continue }
            if i < pool.count { await loadCell(cell, with: pool[i]) }
        }
        message = "收藏夹随机播放 · 第 \(roundNumber) 轮"
    }

    // MARK: 播放结束/失败处理（脚本 videoEndMode: loop | next）
    func handleEnded(_ cell: CellController) async {
        if settings.videoEndMode == "next" {
            await replaceCell(cell)
        } else {
            cell.restart()
        }
    }
    func handleFailed(_ cell: CellController, _ msg: String) async {
        if let item = cell.item { failedPickcodes.insert(item.pickcode.lowercased()) }
        cell.status = "播放失败，已跳过：\(msg)"
        try? await Task.sleep(nanoseconds: 600_000_000)
        await replaceCell(cell)
    }

    // MARK: 同目录连播
    func enterSameFolder(from cell: CellController) async {
        guard let item = cell.item else { return }
        var path = item.folderPath
        if item.pathParentUnknown || path.isEmpty {
            if let segs = try? await api.readVideoFolder(parentId: item.parentId) {
                path = "/" + segs.map { $0.1 }.joined(separator: "/")
            }
        }
        sameFolder = (cid: item.parentId, path: path.isEmpty ? "/" : path)
        countCache.removeAll()
        message = "同目录随机播放 · \(sameFolder!.path)"
    }
    func exitSameFolder() {
        sameFolder = nil
        countCache.removeAll()
        message = "已退出同目录模式，恢复全局随机候选"
    }
    func onVerificationDone() async {
        showVerification = false
        if let retry = pendingRetry {
            pendingRetry = nil
            await retry()
        }
    }
    func resetRound() {
        usedPickcodes = []; failedPickcodes = []; roundNumber = 0; roundPool = []; roundPoolTotal = 0; countCache.removeAll()
    }
}

enum WKCookieCleaner {
    static func clearAll() {
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records) {}
        }
    }
}
