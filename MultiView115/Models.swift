import Foundation

// MARK: - 115 数据模型（对应脚本 N115DataAdapter.normalizeRecord）

struct VideoItem: Identifiable, Codable, Equatable {
    var id: String            // fid
    var parentId: String      // cid
    var name: String
    var pickcode: String
    var sizeBytes: Int64?
    var path: String
    var isVideo: Bool = true
    var pathParentUnknown: Bool = false
    var folderPath: String { // 所在目录路径（去掉文件名）
        let p = path
        if p.hasSuffix("/" + name) { return String(p.dropLast(name.count + 1)) }
        return p
    }
    func snapshot() -> VideoSnapshot {
        VideoSnapshot(id: id, parentId: parentId, name: name, path: path, sizeBytes: sizeBytes, pickcode: pickcode)
    }
}

struct FolderItem: Identifiable, Codable, Equatable {
    var id: String            // cid
    var parentId: String
    var name: String
    var path: String
}

struct VideoSnapshot: Codable, Equatable {
    var id: String = ""
    var parentId: String = ""
    var name: String = ""
    var path: String = ""
    var sizeBytes: Int64? = nil
    var pickcode: String? = nil
    func toVideoItem(pickcode pc: String) -> VideoItem? {
        guard !id.isEmpty else { return nil }
        return VideoItem(id: id, parentId: parentId, name: name, pickcode: pc, sizeBytes: sizeBytes, path: path)
    }
}

// MARK: - 筛选（对应脚本 normalizeFilters）

struct SelectedFolder: Identifiable, Codable, Equatable {
    var cid: String
    var name: String
    var path: String
    var recursive: Bool = true
    var id: String { cid }
}

struct ExploreFilters: Codable, Equatable {
    var keyword: String = ""            // 包含关键词（keywordLines 时每行一个，命中任一）
    var excludeKeyword: String = ""     // 排除关键词（每行一个，优先）
    var keywordLines: Bool = false
    var matchParent: Bool = false       // 同时匹配父目录名
    var folderPath: String = ""         // 路径包含过滤
    var minSizeMB: String = ""
    var maxSizeMB: String = ""
    var replaceCount: Int = 0           // 0 = 全部未锁定格
    var favoritesOnly: Bool = false
    var sourceMode: String = "full-disk" // "full-disk" | "folders"
    var folders: [SelectedFolder] = []

    var includeTerms: [String] {
        if keywordLines {
            return keyword.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let k = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? [] : [k]
    }
    var excludeTerms: [String] {
        excludeKeyword.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    var minSizeBytes: Int64? {
        guard let v = Double(minSizeMB), v > 0 else { return nil }
        return Int64(v * 1024 * 1024)
    }
    var maxSizeBytes: Int64? {
        guard let v = Double(maxSizeMB), v >= 0, !maxSizeMB.isEmpty else { return nil }
        return Int64(v * 1024 * 1024)
    }
    func validationError() -> String? {
        if let mn = Double(minSizeMB), !minSizeMB.isEmpty, mn < 0 { return "最小文件大小必须是大于等于0的数字" }
        if let mx = Double(maxSizeMB), !maxSizeMB.isEmpty, mx < 0 { return "最大文件大小必须是大于等于0的数字" }
        if let mn = Double(minSizeMB), let mx = Double(maxSizeMB), !minSizeMB.isEmpty, !maxSizeMB.isEmpty, mx < mn { return "最大文件大小不能小于最小文件大小" }
        if replaceCount < 0 || replaceCount > 12 { return "本次替换数量必须是0到12之间的整数（0表示全部未锁定窗口）" }
        if sourceMode == "folders" && folders.isEmpty { return "请至少选择一个文件夹，或切换到整个网盘范围" }
        return nil
    }
    func passesLocal(_ item: VideoItem) -> Bool {
        var hay = item.name + "\n" + item.path
        if matchParent { hay += "\n" + item.folderPath }
        let lower = hay.lowercased()
        if !folderPath.isEmpty && !item.path.lowercased().contains(folderPath.lowercased()) { return false }
        let inc = includeTerms
        if !inc.isEmpty && !inc.contains(where: { lower.contains($0.lowercased()) }) { return false }
        if excludeTerms.contains(where: { lower.contains($0.lowercased()) }) { return false }
        if let mn = minSizeBytes, let s = item.sizeBytes, s < mn { return false }
        if let mx = maxSizeBytes, let s = item.sizeBytes, s > mx { return false }
        return true
    }
}

struct FilterProfile: Identifiable, Codable, Equatable {
    var profileId: String
    var name: String
    var filters: ExploreFilters
    var id: String { profileId }
}

// MARK: - 布局与播放器设置（对应脚本 normalizePlayerSettings）

enum LayoutMode: String, Codable, CaseIterable {
    case grid, main2, main5, mainDual
    var label: String {
        switch self {
        case .grid: return "等分网格"
        case .main2: return "1大2小"
        case .main5: return "1大5小"
        case .mainDual: return "双主画面"
        }
    }
    func cellCount(gridCount: Int, dualSmall: Int) -> Int {
        switch self {
        case .grid: return gridCount
        case .main2: return 3
        case .main5: return 6
        case .mainDual: return 2 + dualSmall
        }
    }
}

/// 画中画模式（v1.2.9 恢复设置页分段入口）：mosaic 时网格区域显示拼图合成表面，
/// 且条件满足（多格、非放大）时画中画走拼图控制器（全部画面拼进一个窗口）；
/// single 时各格显示自身画面，画中画一律走出声格单格路。
enum PipMode: String, Codable, CaseIterable {
    case single, mosaic
    var label: String {
        switch self {
        case .single: return "单格（出声格）"
        case .mosaic: return "拼图（全部画面）"
        }
    }
}

struct PlayerSettings: Codable, Equatable {
    var layoutMode: LayoutMode = .grid
    var layoutCount: Int = 4            // grid: 2/4/6/9/12
    var dualSmallCount: Int = 3         // mainDual 小窗 1~7
    var audioSourceIndex: Int = -1      // -1 = 跟随焦点/第一格
    var smartAspectMode: Bool = true
    var videoEndMode: String = "loop"   // loop | next
    var pipEnabled: Bool = true         // 画中画总开关（自动+手动）
    var pipMode: PipMode = .mosaic      // 画中画模式：single 单格 / mosaic 拼图，默认拼图
    var filters: ExploreFilters = ExploreFilters()
    var cellCount: Int { layoutMode.cellCount(gridCount: layoutCount, dualSmall: dualSmallCount) }
}

extension PlayerSettings {
    enum CodingKeys: String, CodingKey { case layoutMode, layoutCount, dualSmallCount, audioSourceIndex, smartAspectMode, videoEndMode, pipEnabled, pipMode, filters }
    /// 自定义解码：所有字段缺键时用默认值——老版本存档/脚本备份缺新字段时不能整份解码失败（会连带丢收藏与标记）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layoutMode = try c.decodeIfPresent(LayoutMode.self, forKey: .layoutMode) ?? .grid
        layoutCount = try c.decodeIfPresent(Int.self, forKey: .layoutCount) ?? 4
        dualSmallCount = try c.decodeIfPresent(Int.self, forKey: .dualSmallCount) ?? 3
        audioSourceIndex = try c.decodeIfPresent(Int.self, forKey: .audioSourceIndex) ?? -1
        smartAspectMode = try c.decodeIfPresent(Bool.self, forKey: .smartAspectMode) ?? true
        videoEndMode = try c.decodeIfPresent(String.self, forKey: .videoEndMode) ?? "loop"
        pipEnabled = try c.decodeIfPresent(Bool.self, forKey: .pipEnabled) ?? true
        pipMode = try c.decodeIfPresent(PipMode.self, forKey: .pipMode) ?? .mosaic
        filters = try c.decodeIfPresent(ExploreFilters.self, forKey: .filters) ?? ExploreFilters()
    }
}

// MARK: - 本地偏好（对应脚本 IndexedDB 偏好库）

struct VideoPreference: Codable, Equatable {
    var pickcode: String
    var favorite: Bool = false
    var excluded: Bool = false
    var disliked: Bool = false
    var snapshot: VideoSnapshot? = nil
    var createdAt: Double = 0
    var updatedAt: Double = 0
}

struct FavoriteFolder: Identifiable, Codable, Equatable {
    var folderId: String
    var name: String
    var isDefault: Bool = false
    var sortOrder: Int = 0
    var createdAt: Double = 0
    var updatedAt: Double = 0
    var id: String { folderId }
    static let defaultId = "default"
}

struct FavoriteFolderItem: Codable, Equatable {
    var folderId: String
    var pickcode: String
    var addedAt: Double = 0
    var snapshot: VideoSnapshot? = nil
}

struct RecentDirectory: Codable, Equatable, Identifiable {
    var rootCid: String
    var name: String
    var path: String
    var recursive: Bool = true
    var updatedAt: Double = 0
    var id: String { rootCid + (recursive ? "-r" : "-n") }
}

struct AccountData: Codable {
    var preferences: [String: VideoPreference] = [:]   // pickcode -> pref
    var favoriteFolders: [FavoriteFolder] = []
    var favoriteItems: [FavoriteFolderItem] = []
    var profiles: [FilterProfile] = []
    var settings: PlayerSettings = PlayerSettings()
    var recentDirectories: [RecentDirectory] = []
}

// MARK: - 备份（兼容脚本格式 115-multiview-player-backup v1）

struct BackupFile: Codable {
    var format: String = "115-multiview-player-backup"
    var version: Int = 1
    var exportedAt: String = ""
    var data: BackupData
}
struct BackupData: Codable {
    var preferences: [BackupPreference] = []
    var profiles: [BackupProfile] = []
    var settings: PlayerSettings? = nil
    var recentDirectories: [BackupRecent] = []
    var favoriteFolders: [BackupFavFolder] = []
    var favoriteFolderItems: [BackupFavItem] = []
    var currentRound: BackupRound? = nil
}
struct BackupPreference: Codable {
    var pickcode: String
    var favorite: Bool = false
    var excluded: Bool = false
    var disliked: Bool? = nil
    var snapshot: VideoSnapshot? = nil
    var createdAt: Double = 0
    var updatedAt: Double = 0
}
struct BackupProfile: Codable {
    var profileId: String
    var name: String
    var filters: ExploreFilters
    var sortOrder: Int? = nil
}
struct BackupRecent: Codable {
    var rootCid: String
    var name: String? = nil
    var path: String? = nil
    var recursive: Bool? = nil
    var updatedAt: Double = 0
}
struct BackupFavFolder: Codable {
    var folderId: String
    var name: String
    var isDefault: Bool = false
    var sortOrder: Int = 0
    var createdAt: Double = 0
    var updatedAt: Double = 0
}
struct BackupFavItem: Codable {
    var folderId: String
    var pickcode: String
    var addedAt: Double = 0
    var snapshot: VideoSnapshot? = nil
}
struct BackupRound: Codable {
    var roundNumber: Int = 0
    var usedPickcodes: [String] = []
    var failedPickcodes: [String] = []
}
