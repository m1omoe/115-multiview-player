import SwiftUI

/// 网盘浏览：目录分页、关键词搜索、点播/收藏/标记
struct BrowseView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var stack: [(cid: String, name: String, path: String)] = [("0", "全部文件", "/")]
    @State private var folders: [FolderItem] = []
    @State private var videos: [VideoItem] = []
    @State private var total = 0
    @State private var loading = false
    @State private var errorText = ""
    @State private var searchText = ""
    @State private var searching = false
    private var current: (cid: String, name: String, path: String) { stack.last! }

    var body: some View {
        NavigationStack {
            List {
                if !errorText.isEmpty { Text(errorText).foregroundColor(.red).font(.footnote) }
                if stack.count > 1 || searching {
                    Button("← 返回") {
                        if searching { searching = false; searchText = "" }
                        else { stack.removeLast() }
                        Task { await reload() }
                    }
                }
                if !folders.isEmpty {
                    Section("文件夹") {
                        ForEach(folders) { f in
                            HStack {
                                Button {
                                    stack.append((f.id, f.name, f.path))
                                    Task { await reload() }
                                } label: {
                                    HStack { Image(systemName: "folder.fill").foregroundColor(.orange); Text(f.name).foregroundColor(.primary) }
                                }
                                Spacer()
                                Menu {
                                    Button("随机播放此文件夹") {
                                        app.updateSettings { s in
                                            s.filters.sourceMode = "folders"
                                            s.filters.folders = [SelectedFolder(cid: f.id, name: f.name, path: f.path, recursive: true)]
                                        }
                                        Task { await app.startExplore() }
                                    }
                                    Button("设为探索范围（递归）") {
                                        app.updateSettings { s in
                                            s.filters.sourceMode = "folders"
                                            if !s.filters.folders.contains(where: { $0.cid == f.id }) {
                                                s.filters.folders.append(SelectedFolder(cid: f.id, name: f.name, path: f.path, recursive: true))
                                            }
                                        }
                                    }
                                } label: { Image(systemName: "ellipsis.circle") }
                            }
                        }
                    }
                }
                Section("视频（\(videos.count)/\(total)）") {
                    ForEach(videos) { v in VideoRow(video: v) }
                    if videos.count < total {
                        Button(loading ? "加载中…" : "加载更多") { Task { await loadMore() } }.disabled(loading)
                    }
                }
                if loading && videos.isEmpty { ProgressView() }
            }
            .navigationTitle(current.name)
            .searchable(text: $searchText, prompt: "搜索当前网盘")
            .onSubmit(of: .search) { searching = true; Task { await reload() } }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .task { await reload() }
        }
    }
    @MainActor
    private func reload() async {
        loading = true; errorText = ""; videos = []; folders = []; total = 0
        do {
            if searching && !searchText.isEmpty {
                let page = try await API115.shared.searchPage(keyword: searchText, cid: "0", offset: 0, limit: 100)
                folders = page.folders; videos = page.videos; total = page.count
            } else {
                let page = try await API115.shared.readDirectory(cid: current.cid, offset: 0, limit: 100)
                folders = page.folders; videos = page.videos
                total = page.count - page.folders.count
                if current.cid != "0" {
                    store.recordRecent(cid: current.cid, name: current.name, path: current.path, recursive: false)
                }
            }
        } catch let e as APIError where e.isVerification {
            app.showVerification = true
        } catch { errorText = error.localizedDescription }
        loading = false
    }
    @MainActor
    private func loadMore() async {
        loading = true
        do {
            let offset = videos.count + (searching ? folders.count : folders.count)
            if searching {
                let page = try await API115.shared.searchPage(keyword: searchText, cid: "0", offset: offset, limit: 100)
                videos += page.videos
            } else {
                let page = try await API115.shared.readDirectory(cid: current.cid, offset: videos.count + folders.count, limit: 100)
                videos += page.videos
            }
        } catch { errorText = error.localizedDescription }
        loading = false
    }
}

struct VideoRow: View {
    let video: VideoItem
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var showFolderPicker = false
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(video.name).font(.subheadline).lineLimit(2)
                Text(sizeText + (video.path.isEmpty ? "" : " · " + video.path))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer()
            if store.preference(video.pickcode)?.favorite == true { Image(systemName: "heart.fill").foregroundColor(.red).font(.caption) }
            if store.preference(video.pickcode)?.disliked == true { Image(systemName: "hand.thumbsdown.fill").foregroundColor(.orange).font(.caption) }
            Menu {
                Button("播放（放进播放器）") { Task { await app.playSingle(video) } }
                Button("同目录连播") {
                    Task {
                        if let first = app.visibleCells.first { await app.loadCell(first, with: video) }
                        await app.enterSameFolder(from: app.visibleCells[0])
                    }
                }
                Button("加入收藏夹…") { showFolderPicker = true }
                Button("标记喜欢") { store.setLikeDislike(item: video, mark: "like") }
                Button("标记不喜欢") { store.setLikeDislike(item: video, mark: "dislike") }
                Button("排除（随机不再抽到）") { store.setMark(pickcode: video.pickcode, snapshot: video.snapshot(), excluded: true) }
            } label: { Image(systemName: "ellipsis.circle") }
        }
        .sheet(isPresented: $showFolderPicker) { AddToFolderSheet(item: video) }
    }
    private var sizeText: String {
        guard let s = video.sizeBytes else { return "" }
        return ByteCountFormatter.string(fromByteCount: s, countStyle: .file)
    }
}
