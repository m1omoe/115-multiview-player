import Foundation
import SwiftUI
import WebKit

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

    var settings: PlayerSettings { store.data.settings }
    var visibleCells: [CellController] { Array(cells.prefix(settings.cellCount)) }

    init() {
        for cell in cells {
            cell.onEnded = { [weak self] c in Task { await self?.handleEnded(c) } }
            cell.onFailed = { [weak self] c, msg in Task { await self?.handleFailed(c, msg) } }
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
        mutate(&s)
        // 归一化（脚本 normalizePlayerSettings）
        if ![2, 4, 6, 9, 12].contains(s.layoutCount) { s.layoutCount = 4 }
        s.dualSmallCount = max(1, min(7, s.dualSmallCount))
        store.data.settings = s
        store.save()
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
        updatePipAutoTarget(audioIdx: audioIdx)
    }
    /// 自动画中画只给一格开：优先出声格（有内容时），否则主格中正在播的格，再否则任意正在播的格；
    /// 焦点/出声/布局/加载变化都走 updateAudio，这里随之迁移
    private func updatePipAutoTarget(audioIdx: Int) {
        var target: Int? = nil
        if settings.pipEnabled {
            if visibleCells.indices.contains(audioIdx), visibleCells[audioIdx].item != nil {
                target = audioIdx
            } else if let i = visibleCells.firstIndex(where: { $0.isMain && $0.item != nil && $0.isPlayingNow }) {
                target = i
            } else if let i = visibleCells.firstIndex(where: { $0.item != nil && $0.isPlayingNow }) {
                target = i
            }
        }
        for (i, cell) in visibleCells.enumerated() { cell.setPipAutoStart(i == target) }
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
