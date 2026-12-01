import SwiftUI

/// 随机探索设置（对应脚本探索对话框：范围 + 筛选 + 方案）
struct ExploreView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @Environment(\.dismiss) var dismiss
    @State private var filters: ExploreFilters = ExploreFilters()
    @State private var showFolderPicker = false
    @State private var profileName = ""
    @State private var showSaveProfile = false
    @State private var errorText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("探索范围") {
                    Picker("范围", selection: $filters.sourceMode) {
                        Text("整个网盘").tag("full-disk")
                        Text("指定文件夹").tag("folders")
                    }.pickerStyle(.segmented)
                    if filters.sourceMode == "folders" {
                        ForEach(filters.folders) { f in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(f.name).font(.subheadline)
                                    Text(f.path).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Toggle("含子目录", isOn: Binding(
                                    get: { f.recursive },
                                    set: { v in if let i = filters.folders.firstIndex(of: f) { filters.folders[i].recursive = v } }
                                )).labelsHidden()
                                Button(role: .destructive) {
                                    filters.folders.removeAll { $0.cid == f.cid }
                                } label: { Image(systemName: "trash") }
                            }
                        }
                        Button("选择文件夹…") { showFolderPicker = true }
                    }
                    Toggle("只从收藏（喜欢）中抽", isOn: $filters.favoritesOnly)
                }
                Section(header: Text("筛选条件"), footer: Text("关键词每行填写一个时包含命中任意一行，排除优先。大小筛选由115接口在取样时生效。")) {
                    Toggle("关键词按行（多个）", isOn: $filters.keywordLines)
                    TextField("包含关键词", text: $filters.keyword, axis: .vertical).lineLimit(1...4)
                    TextField("排除关键词（每行一个）", text: $filters.excludeKeyword, axis: .vertical).lineLimit(1...4)
                    TextField("文件夹路径包含", text: $filters.folderPath)
                    Toggle("同时匹配父目录名", isOn: $filters.matchParent)
                    HStack {
                        TextField("最小 MB", text: $filters.minSizeMB).keyboardType(.decimalPad)
                        TextField("最大 MB", text: $filters.maxSizeMB).keyboardType(.decimalPad)
                    }
                    Stepper(filters.replaceCount == 0 ? "换一批：全部未锁定格" : "换一批：\(filters.replaceCount) 格", value: $filters.replaceCount, in: 0...12)
                }
                Section("筛选方案") {
                    if store.data.profiles.isEmpty { Text("暂无保存的方案").foregroundColor(.secondary) }
                    ForEach(store.data.profiles) { p in
                        HStack {
                            Button(p.name) { filters = p.filters }
                            Spacer()
                            Button("更新") { store.updateProfileFilters(p.profileId, filters: filters) }
                                .font(.caption)
                            Button(role: .destructive) { store.deleteProfile(p.profileId) } label: { Image(systemName: "trash") }
                        }
                    }.onMove { s, d in store.moveProfiles(from: s, to: d) }
                    Button("把当前筛选另存为方案…") { showSaveProfile = true }
                }
                if !store.data.recentDirectories.isEmpty {
                    Section("最近目录") {
                        ForEach(store.data.recentDirectories) { r in
                            Button {
                                filters.sourceMode = "folders"
                                if !filters.folders.contains(where: { $0.cid == r.rootCid }) {
                                    filters.folders.append(SelectedFolder(cid: r.rootCid, name: r.name, path: r.path, recursive: r.recursive))
                                }
                            } label: {
                                HStack { Text(r.name); Spacer(); Text(r.path).font(.caption2).foregroundColor(.secondary).lineLimit(1) }
                            }
                        }
                        Button("清除最近目录", role: .destructive) { store.clearRecent() }
                    }
                }
                if !errorText.isEmpty { Section { Text(errorText).foregroundColor(.red) } }
            }
            .navigationTitle("随机探索")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开启探索") {
                        if let e = filters.validationError() { errorText = e; return }
                        app.updateSettings { $0.filters = filters }
                        dismiss()
                        Task { await app.startExplore() }
                    }.bold()
                }
            }
            .onAppear { filters = app.settings.filters }
            .sheet(isPresented: $showFolderPicker) {
                FolderPickerView(selected: $filters.folders)
            }
            .alert("保存方案", isPresented: $showSaveProfile) {
                TextField("方案名称", text: $profileName)
                Button("保存") {
                    if !profileName.isEmpty { store.saveProfile(name: profileName, filters: filters); profileName = "" }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}

/// 文件夹多选器（浏览目录树勾选）
struct FolderPickerView: View {
    @Binding var selected: [SelectedFolder]
    @Environment(\.dismiss) var dismiss
    @State private var stack: [(cid: String, name: String, path: String)] = [("0", "全部文件", "/")]
    @State private var folders: [FolderItem] = []
    @State private var loading = false
    @State private var errorText = ""
    private var current: (cid: String, name: String, path: String) { stack.last! }

    var body: some View {
        NavigationStack {
            List {
                if stack.count > 1 {
                    Button("← 返回上级") {
                        stack.removeLast()
                        Task { await load() }
                    }
                }
                Section(current.path) {
                    ForEach(folders) { f in
                        HStack {
                            Button {
                                stack.append((f.id, f.name, f.path))
                                Task { await load() }
                            } label: {
                                HStack { Image(systemName: "folder"); Text(f.name).foregroundColor(.primary) }
                            }
                            Spacer()
                            Button {
                                if selected.contains(where: { $0.cid == f.id }) {
                                    selected.removeAll { $0.cid == f.id }
                                } else {
                                    selected.append(SelectedFolder(cid: f.id, name: f.name, path: f.path, recursive: true))
                                }
                            } label: {
                                Image(systemName: selected.contains(where: { $0.cid == f.id }) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
                if !errorText.isEmpty { Text(errorText).foregroundColor(.red).font(.footnote) }
                if loading { ProgressView() }
            }
            .navigationTitle("选择文件夹")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成（已选 \(selected.count)）") { dismiss() } }
            }
            .task { await load() }
        }
    }
    private func load() async {
        loading = true; errorText = ""
        do {
            var all: [FolderItem] = []
            var offset = 0
            while true {
                let page = try await API115.shared.readDirectory(cid: current.cid, offset: offset, limit: 200)
                all += page.folders
                offset += page.folders.count + page.videos.count + page.files.count
                if offset >= page.count || page.count == 0 { break }
            }
            folders = all
        } catch { errorText = error.localizedDescription }
        loading = false
    }
}
