import Foundation
import Combine

/// 按账号隔离的本地数据（对应脚本 IndexedDB 偏好库），存为 Application Support 下 JSON。
final class LocalStore: ObservableObject {
    @Published var data: AccountData = AccountData()
    private(set) var accountId: String = ""
    private var fileURL: URL?

    func load(accountId: String) {
        self.accountId = accountId
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("account-\(accountId).json")
        if let url = fileURL, let raw = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(AccountData.self, from: raw) {
            data = decoded
        } else {
            data = AccountData()
        }
        ensureDefaultFolder()
    }
    func save() {
        guard let url = fileURL, let raw = try? JSONEncoder().encode(data) else { return }
        try? raw.write(to: url, options: .atomic)
        objectWillChange.send()
    }
    private func ensureDefaultFolder() {
        if !data.favoriteFolders.contains(where: { $0.folderId == FavoriteFolder.defaultId }) {
            data.favoriteFolders.insert(FavoriteFolder(folderId: FavoriteFolder.defaultId, name: "默认收藏夹", isDefault: true, sortOrder: -1, createdAt: Date().timeIntervalSince1970 * 1000, updatedAt: Date().timeIntervalSince1970 * 1000), at: 0)
        }
    }

    // MARK: 标记
    func preference(_ pc: String) -> VideoPreference? { data.preferences[pc.lowercased()] }
    var favoritePickcodes: Set<String> { Set(data.preferences.values.filter { $0.favorite }.map { $0.pickcode }) }
    var excludedPickcodes: Set<String> { Set(data.preferences.values.filter { $0.excluded }.map { $0.pickcode }) }
    var dislikedPickcodes: Set<String> { Set(data.preferences.values.filter { $0.disliked }.map { $0.pickcode }) }
    var markedCount: Int { data.preferences.count }

    func setMark(pickcode raw: String, snapshot: VideoSnapshot?, like: Bool? = nil, dislike: Bool? = nil, excluded: Bool? = nil) {
        let pc = raw.lowercased(); guard !pc.isEmpty else { return }
        let now = Date().timeIntervalSince1970 * 1000
        var pref = data.preferences[pc] ?? VideoPreference(pickcode: pc, createdAt: now)
        if let like = like {
            pref.favorite = like
            if like { addToFolder(folderId: FavoriteFolder.defaultId, pickcode: pc, snapshot: snapshot) }
            else { removeFromFolder(folderId: FavoriteFolder.defaultId, pickcode: pc) }
        }
        if let dislike = dislike { pref.disliked = dislike }
        if let excluded = excluded { pref.excluded = excluded }
        if let s = snapshot { pref.snapshot = s }
        pref.updatedAt = now
        if !pref.favorite && !pref.excluded && !pref.disliked {
            data.preferences.removeValue(forKey: pc)
        } else {
            data.preferences[pc] = pref
        }
        save()
    }
    /// 喜欢/不喜欢互斥标记（脚本 setVideoMarks：like/dislike/取消）
    func setLikeDislike(item: VideoItem, mark: String) { // "like" | "dislike" | ""
        let pc = item.pickcode.lowercased()
        let current = preference(pc)
        let nextLike = mark == "like" ? !(current?.favorite ?? false) : false
        let nextDislike = mark == "dislike" ? !(current?.disliked ?? false) : false
        if mark == "like" {
            setMark(pickcode: pc, snapshot: item.snapshot(), like: nextLike, dislike: false)
        } else if mark == "dislike" {
            setMark(pickcode: pc, snapshot: item.snapshot(), like: false, dislike: nextDislike)
        }
    }
    func clearExclusions() {
        for key in Array(data.preferences.keys) {
            if var p = data.preferences[key], p.excluded {
                p.excluded = false
                if !p.favorite && !p.disliked { data.preferences.removeValue(forKey: key) } else { data.preferences[key] = p }
            }
        }
        save()
    }

    // MARK: 收藏夹
    func folderItems(_ folderId: String) -> [FavoriteFolderItem] {
        data.favoriteItems.filter { $0.folderId == folderId }.sorted { $0.addedAt > $1.addedAt }
    }
    func folderItemCount(_ folderId: String) -> Int { data.favoriteItems.filter { $0.folderId == folderId }.count }
    func addToFolder(folderId: String, pickcode raw: String, snapshot: VideoSnapshot?) {
        let pc = raw.lowercased()
        if let idx = data.favoriteItems.firstIndex(where: { $0.folderId == folderId && $0.pickcode == pc }) {
            if let s = snapshot { data.favoriteItems[idx].snapshot = s }
        } else {
            data.favoriteItems.append(FavoriteFolderItem(folderId: folderId, pickcode: pc, addedAt: Date().timeIntervalSince1970 * 1000, snapshot: snapshot))
        }
        if folderId == FavoriteFolder.defaultId {
            var pref = data.preferences[pc] ?? VideoPreference(pickcode: pc, createdAt: Date().timeIntervalSince1970 * 1000)
            pref.favorite = true; if let s = snapshot { pref.snapshot = s }
            pref.updatedAt = Date().timeIntervalSince1970 * 1000
            data.preferences[pc] = pref
        }
    }
    func removeFromFolder(folderId: String, pickcode raw: String) {
        let pc = raw.lowercased()
        data.favoriteItems.removeAll { $0.folderId == folderId && $0.pickcode == pc }
        if folderId == FavoriteFolder.defaultId, var pref = data.preferences[pc] {
            pref.favorite = false
            if !pref.excluded && !pref.disliked { data.preferences.removeValue(forKey: pc) } else { data.preferences[pc] = pref }
        }
    }
    func createFolder(name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { throw APIError.api("收藏夹名称不能为空且不能超过40个字符") }
        guard !data.favoriteFolders.contains(where: { $0.name.lowercased() == trimmed.lowercased() }) else { throw APIError.api("已经存在同名收藏夹") }
        let now = Date().timeIntervalSince1970 * 1000
        let fid = "folder-" + String(Int(now), radix: 36) + "-" + UUID().uuidString.prefix(6).lowercased()
        let order = data.favoriteFolders.filter { !$0.isDefault }.count
        data.favoriteFolders.append(FavoriteFolder(folderId: fid, name: trimmed, isDefault: false, sortOrder: order, createdAt: now, updatedAt: now))
        save()
    }
    func renameFolder(_ folderId: String, name: String) throws {
        guard folderId != FavoriteFolder.defaultId else { throw APIError.api("默认收藏夹不能重命名") }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { throw APIError.api("收藏夹名称不能为空且不能超过40个字符") }
        guard !data.favoriteFolders.contains(where: { $0.folderId != folderId && $0.name.lowercased() == trimmed.lowercased() }) else { throw APIError.api("已经存在同名收藏夹") }
        guard let idx = data.favoriteFolders.firstIndex(where: { $0.folderId == folderId }) else { return }
        data.favoriteFolders[idx].name = trimmed
        data.favoriteFolders[idx].updatedAt = Date().timeIntervalSince1970 * 1000
        save()
    }
    func deleteFolder(_ folderId: String) {
        guard folderId != FavoriteFolder.defaultId else { return }
        data.favoriteFolders.removeAll { $0.folderId == folderId }
        data.favoriteItems.removeAll { $0.folderId == folderId }
        save()
    }
    /// 与 List.onMove 语义一致的元素移动（手写实现，不依赖框架扩展）
    static func moveElements<T>(_ array: inout [T], from source: IndexSet, to destination: Int) {
        let moving = source.sorted().map { array[$0] }
        for idx in source.sorted(by: >) { array.remove(at: idx) }
        let insertAt = destination - source.filter { $0 < destination }.count
        array.insert(contentsOf: moving, at: max(0, min(insertAt, array.count)))
    }
    func moveFolder(from source: IndexSet, to destination: Int) {
        var custom = data.favoriteFolders.filter { !$0.isDefault }.sorted { $0.sortOrder < $1.sortOrder }
        Self.moveElements(&custom, from: source, to: destination)
        for (i, f) in custom.enumerated() {
            if let idx = data.favoriteFolders.firstIndex(where: { $0.folderId == f.folderId }) {
                data.favoriteFolders[idx].sortOrder = i
            }
        }
        save()
    }
    func sortedFolders() -> [FavoriteFolder] {
        let def = data.favoriteFolders.filter { $0.isDefault }
        let custom = data.favoriteFolders.filter { !$0.isDefault }.sorted { $0.sortOrder < $1.sortOrder }
        return def + custom
    }

    // MARK: 最近目录
    func recordRecent(cid: String, name: String, path: String, recursive: Bool) {
        data.recentDirectories.removeAll { $0.rootCid == cid && $0.recursive == recursive }
        data.recentDirectories.insert(RecentDirectory(rootCid: cid, name: name, path: path, recursive: recursive, updatedAt: Date().timeIntervalSince1970 * 1000), at: 0)
        data.recentDirectories = Array(data.recentDirectories.prefix(5))
        save()
    }
    func clearRecent() { data.recentDirectories = []; save() }

    // MARK: 设置/方案
    func saveSettings() { save() }
    func saveProfile(name: String, filters: ExploreFilters) {
        data.profiles.append(FilterProfile(profileId: "explore-" + UUID().uuidString, name: name, filters: filters))
        save()
    }
    func deleteProfile(_ id: String) { data.profiles.removeAll { $0.profileId == id }; save() }
    func renameProfile(_ id: String, name: String) {
        if let idx = data.profiles.firstIndex(where: { $0.profileId == id }) { data.profiles[idx].name = name; save() }
    }
    func updateProfileFilters(_ id: String, filters: ExploreFilters) {
        if let idx = data.profiles.firstIndex(where: { $0.profileId == id }) { data.profiles[idx].filters = filters; save() }
    }
    func moveProfiles(from source: IndexSet, to destination: Int) {
        Self.moveElements(&data.profiles, from: source, to: destination); save()
    }

    // MARK: 备份导出/导入（脚本格式）
    func makeBackup(roundNumber: Int, used: [String], failed: [String]) -> BackupFile {
        let prefs = data.preferences.values.sorted { $0.pickcode < $1.pickcode }.map {
            BackupPreference(pickcode: $0.pickcode, favorite: $0.favorite, excluded: $0.excluded, disliked: $0.disliked ? true : nil, snapshot: $0.snapshot, createdAt: $0.createdAt, updatedAt: $0.updatedAt)
        }
        let profiles = data.profiles.enumerated().map { BackupProfile(profileId: $0.element.profileId, name: $0.element.name, filters: $0.element.filters, sortOrder: $0.offset) }
        let recents = data.recentDirectories.map { BackupRecent(rootCid: $0.rootCid, name: $0.name, path: $0.path, recursive: $0.recursive, updatedAt: $0.updatedAt) }
        let folders = sortedFolders().map { BackupFavFolder(folderId: $0.folderId, name: $0.name, isDefault: $0.isDefault, sortOrder: $0.sortOrder, createdAt: $0.createdAt, updatedAt: $0.updatedAt) }
        let items = data.favoriteItems.map { BackupFavItem(folderId: $0.folderId, pickcode: $0.pickcode, addedAt: $0.addedAt, snapshot: $0.snapshot) }
        let dataPart = BackupData(preferences: prefs, profiles: profiles, settings: data.settings, recentDirectories: recents, favoriteFolders: folders, favoriteFolderItems: items, currentRound: BackupRound(roundNumber: roundNumber, usedPickcodes: used, failedPickcodes: failed))
        let fmt = ISO8601DateFormatter()
        return BackupFile(exportedAt: fmt.string(from: Date()), data: dataPart)
    }
    func importBackup(_ backup: BackupFile, replace: Bool) -> BackupRound? {
        let d = backup.data
        if replace {
            data.preferences = [:]; data.profiles = []; data.recentDirectories = []
            data.favoriteFolders = []; data.favoriteItems = []
        }
        for p in d.preferences {
            let pc = p.pickcode.lowercased()
            data.preferences[pc] = VideoPreference(pickcode: pc, favorite: p.favorite, excluded: p.excluded, disliked: p.disliked ?? false, snapshot: p.snapshot, createdAt: p.createdAt, updatedAt: p.updatedAt)
        }
        for f in d.favoriteFolders {
            if let idx = data.favoriteFolders.firstIndex(where: { $0.folderId == f.folderId }) {
                data.favoriteFolders[idx].name = f.name; data.favoriteFolders[idx].sortOrder = f.sortOrder
            } else {
                data.favoriteFolders.append(FavoriteFolder(folderId: f.folderId, name: f.name, isDefault: f.isDefault, sortOrder: f.sortOrder, createdAt: f.createdAt, updatedAt: f.updatedAt))
            }
        }
        for it in d.favoriteFolderItems {
            let pc = it.pickcode.lowercased()
            if !data.favoriteItems.contains(where: { $0.folderId == it.folderId && $0.pickcode == pc }) {
                data.favoriteItems.append(FavoriteFolderItem(folderId: it.folderId, pickcode: pc, addedAt: it.addedAt, snapshot: it.snapshot))
            }
        }
        for pr in d.profiles {
            if !data.profiles.contains(where: { $0.profileId == pr.profileId }) {
                data.profiles.append(FilterProfile(profileId: pr.profileId, name: pr.name, filters: pr.filters))
            }
        }
        if let s = d.settings { data.settings = s }
        for r in d.recentDirectories {
            if !data.recentDirectories.contains(where: { $0.rootCid == r.rootCid }) {
                data.recentDirectories.append(RecentDirectory(rootCid: r.rootCid, name: r.name ?? "", path: r.path ?? "", recursive: r.recursive ?? true, updatedAt: r.updatedAt))
            }
        }
        ensureDefaultFolder()
        save()
        return d.currentRound
    }
}
