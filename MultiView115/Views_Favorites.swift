import SwiftUI

/// 收藏与标记：多收藏夹 CRUD/排序、喜欢/不喜欢清单、不喜欢丢回收站、清除排除
struct FavoritesView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renameTarget: FavoriteFolder? = nil
    @State private var renameText = ""
    @State private var confirmRecycle: VideoPreference? = nil
    @State private var statusText = ""

    private var likes: [VideoPreference] { store.data.preferences.values.filter { $0.favorite }.sorted { $0.updatedAt > $1.updatedAt } }
    private var dislikes: [VideoPreference] { store.data.preferences.values.filter { $0.disliked }.sorted { $0.updatedAt > $1.updatedAt } }
    private var excluded: [VideoPreference] { store.data.preferences.values.filter { $0.excluded }.sorted { $0.updatedAt > $1.updatedAt } }

    var body: some View {
        NavigationStack {
            List {
                if !statusText.isEmpty { Section { Text(statusText).font(.footnote).foregroundColor(.secondary) } }
                Section(header: Text("收藏夹")) {
                    ForEach(store.sortedFolders()) { folder in
                        NavigationLink {
                            FavoriteFolderDetail(folder: folder)
                        } label: {
                            HStack {
                                Image(systemName: folder.isDefault ? "folder.fill" : "folder")
                                Text(folder.name)
                                Spacer()
                                Text("\(store.folderItemCount(folder.folderId))").foregroundColor(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            if !folder.isDefault {
                                Button(role: .destructive) { store.deleteFolder(folder.folderId) } label: { Label("删除", systemImage: "trash") }
                                Button { renameTarget = folder; renameText = folder.name } label: { Label("重命名", systemImage: "pencil") }
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button {
                                Task { await app.playFromFavoriteFolder(folder.folderId) }
                            } label: { Label("随机播放", systemImage: "play.fill") }.tint(.green)
                        }
                    }
                    .onMove { s, d in
                        // 默认夹固定第一位，自定义夹排序（偏移扣掉默认夹）
                        let customCount = store.sortedFolders().filter { !$0.isDefault }.count
                        guard customCount > 0 else { return }
                        var src = IndexSet(); s.forEach { if $0 > 0 { src.insert($0 - 1) } }
                        if !src.isEmpty { store.moveFolder(from: src, to: max(0, d - 1)) }
                    }
                    Button("新建收藏夹…") { showNewFolder = true }
                }
                Section(header: Text("喜欢（\(likes.count)）")) {
                    if likes.isEmpty { Text("暂无").foregroundColor(.secondary) }
                    ForEach(likes, id: \.pickcode) { pref in prefRow(pref) }
                }
                Section(header: Text("不喜欢（\(dislikes.count)）"), footer: Text("不喜欢的视频可逐个丢进115回收站（调用 /rb/delete），操作不可在App内撤销。")) {
                    if dislikes.isEmpty { Text("暂无").foregroundColor(.secondary) }
                    ForEach(dislikes, id: \.pickcode) { pref in
                        HStack {
                            prefRow(pref)
                            Button(role: .destructive) { confirmRecycle = pref } label: { Image(systemName: "trash") }
                        }
                    }
                }
                Section(header: Text("已排除（\(excluded.count)）")) {
                    if excluded.isEmpty { Text("暂无").foregroundColor(.secondary) }
                    ForEach(excluded, id: \.pickcode) { pref in prefRow(pref) }
                    if !excluded.isEmpty {
                        Button("清除全部排除", role: .destructive) { store.clearExclusions() }
                    }
                }
            }
            .navigationTitle("收藏与标记")
            .toolbar { ToolbarItem(placement: .primaryAction) { EditButton() } }
            .alert("新建收藏夹", isPresented: $showNewFolder) {
                TextField("名称（最多40字）", text: $newFolderName)
                Button("创建") {
                    do { try store.createFolder(name: newFolderName); newFolderName = "" }
                    catch { statusText = error.localizedDescription }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("重命名收藏夹", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
                TextField("名称", text: $renameText)
                Button("保存") {
                    if let t = renameTarget {
                        do { try store.renameFolder(t.folderId, name: renameText) } catch { statusText = error.localizedDescription }
                    }
                    renameTarget = nil
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .alert("丢进回收站？", isPresented: Binding(get: { confirmRecycle != nil }, set: { if !$0 { confirmRecycle = nil } })) {
                Button("删除到回收站", role: .destructive) {
                    if let pref = confirmRecycle { Task { await recycle(pref) } }
                    confirmRecycle = nil
                }
                Button("取消", role: .cancel) { confirmRecycle = nil }
            } message: {
                Text(confirmRecycle?.snapshot?.name ?? "")
            }
        }
    }
    @ViewBuilder
    private func prefRow(_ pref: VideoPreference) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(pref.snapshot?.name ?? pref.pickcode).font(.subheadline).lineLimit(2)
                if let p = pref.snapshot?.path, !p.isEmpty { Text(p).font(.caption2).foregroundColor(.secondary).lineLimit(1) }
            }
            Spacer()
            if let snap = pref.snapshot, let item = snap.toVideoItem(pickcode: pref.pickcode) {
                Button { Task { await app.playSingle(item) } } label: { Image(systemName: "play.circle") }
            }
            Menu {
                if let snap = pref.snapshot, let item = snap.toVideoItem(pickcode: pref.pickcode) {
                    Button("播放") { Task { await app.playSingle(item) } }
                }
                Button("取消全部标记") {
                    store.setMark(pickcode: pref.pickcode, snapshot: pref.snapshot, like: false, dislike: false, excluded: false)
                }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }
    @MainActor
    private func recycle(_ pref: VideoPreference) async {
        guard let snap = pref.snapshot, let item = snap.toVideoItem(pickcode: pref.pickcode) else {
            statusText = "缺少文件信息，无法删除"; return
        }
        // 删除前复核账号（脚本同款防护：账号已切换则阻止）
        do {
            let uid = try await API115.shared.resolveAccountId()
            guard uid == app.accountId else { statusText = "当前115账号已切换，已阻止删除"; return }
            try await API115.shared.recycleDelete(item: item)
            store.setMark(pickcode: pref.pickcode, snapshot: nil, like: false, dislike: false, excluded: false)
            statusText = "已移到回收站：\(item.name)"
        } catch let e as APIError where e.isVerification {
            app.showVerification = true
            statusText = "删除被验证拦截，请完成验证后重试"
        } catch {
            statusText = "删除失败：\(error.localizedDescription)"
        }
    }
}

struct FavoriteFolderDetail: View {
    let folder: FavoriteFolder
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var selected: Set<String> = []
    @State private var moveTarget: FavoriteFolder? = nil

    private var items: [FavoriteFolderItem] { store.folderItems(folder.folderId) }
    var body: some View {
        List {
            Section {
                Button {
                    Task { await app.playFromFavoriteFolder(folder.folderId) }
                } label: { Label("随机播放本夹", systemImage: "shuffle") }
            }
            Section("条目（\(items.count)）") {
                ForEach(items, id: \.pickcode) { entry in
                    HStack {
                        Button {
                            if selected.contains(entry.pickcode) { selected.remove(entry.pickcode) } else { selected.insert(entry.pickcode) }
                        } label: {
                            Image(systemName: selected.contains(entry.pickcode) ? "checkmark.circle.fill" : "circle")
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.snapshot?.name ?? entry.pickcode).font(.subheadline).lineLimit(2)
                            if let p = entry.snapshot?.path, !p.isEmpty { Text(p).font(.caption2).foregroundColor(.secondary).lineLimit(1) }
                        }
                        Spacer()
                        if let snap = entry.snapshot, let v = snap.toVideoItem(pickcode: entry.pickcode) {
                            Button { Task { await app.playSingle(v) } } label: { Image(systemName: "play.circle") }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.removeFromFolder(folderId: folder.folderId, pickcode: entry.pickcode); store.save()
                        } label: { Label("移出", systemImage: "trash") }
                    }
                }
            }
            if !selected.isEmpty {
                Section("已选 \(selected.count) 条") {
                    Menu("移动到其他收藏夹…") {
                        ForEach(store.sortedFolders().filter { $0.folderId != folder.folderId }) { target in
                            Button(target.name) {
                                for pc in selected {
                                    let snap = items.first { $0.pickcode == pc }?.snapshot
                                    store.addToFolder(folderId: target.folderId, pickcode: pc, snapshot: snap)
                                    store.removeFromFolder(folderId: folder.folderId, pickcode: pc)
                                }
                                store.save(); selected = []
                            }
                        }
                    }
                    Button("移出所选", role: .destructive) {
                        for pc in selected { store.removeFromFolder(folderId: folder.folderId, pickcode: pc) }
                        store.save(); selected = []
                    }
                }
            }
        }
        .navigationTitle(folder.name)
    }
}
