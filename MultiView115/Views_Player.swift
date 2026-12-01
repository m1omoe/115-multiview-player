import SwiftUI

struct PlayerView: View {
    @EnvironmentObject var app: AppState
    @State private var showExplore = false
    @State private var showLayoutSheet = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Color.black.ignoresSafeArea()
                    layoutContent(size: geo.size)
                }
            }
            .navigationTitle("115多画面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { showExplore = true } label: { Label("随机探索", systemImage: "shuffle") }
                    Spacer()
                    Button {
                        Task { await app.startExplore() }
                    } label: {
                        if app.busy { ProgressView() } else { Label("换一批", systemImage: "arrow.triangle.2.circlepath") }
                    }
                    .disabled(app.busy)
                    Spacer()
                    Button { showLayoutSheet = true } label: { Label("布局 \(app.settings.cellCount)格", systemImage: "rectangle.grid.2x2") }
                }
            }
            .overlay(alignment: .top) {
                VStack(spacing: 4) {
                    if let sf = app.sameFolder {
                        HStack {
                            Text("同目录连播 · \(sf.path)").font(.caption).lineLimit(1)
                            Button("退出") { app.exitSameFolder() }.font(.caption).bold()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.ultraThinMaterial).clipShape(Capsule())
                    }
                    if !app.message.isEmpty {
                        Text(app.message).font(.caption2).foregroundColor(.white)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Color.black.opacity(0.55)).clipShape(Capsule())
                    }
                }.padding(.top, 4)
            }
            .sheet(isPresented: $showExplore) { ExploreView() }
            .sheet(isPresented: $showLayoutSheet) { LayoutSettingsView() }
        }
    }

    private func layoutContent(size: CGSize) -> AnyView {
        if let focus = app.focusIndex, focus < app.visibleCells.count {
            return AnyView(CellView(cell: app.visibleCells[focus]).frame(width: size.width, height: size.height))
        }
        switch app.settings.layoutMode {
        case .grid: return AnyView(gridLayout(size: size))
        case .main2: return AnyView(mainLayout(size: size, smallCount: 2))
        case .main5: return AnyView(mainLayout(size: size, smallCount: 5))
        case .mainDual: return AnyView(dualLayout(size: size))
        }
    }
    private func gridDims(landscape: Bool) -> (Int, Int) {
        let n = app.settings.cellCount
        if landscape {
            switch n { case 2: return (2, 1); case 4: return (2, 2); case 6: return (3, 2); case 9: return (3, 3); case 12: return (4, 3); default: return (2, 2) }
        } else {
            switch n { case 2: return (1, 2); case 4: return (2, 2); case 6: return (2, 3); case 9: return (3, 3); case 12: return (3, 4); default: return (2, 2) }
        }
    }
    private func gridLayout(size: CGSize) -> some View {
        let landscape = size.width >= size.height
        let (cols, rows) = gridDims(landscape: landscape)
        let cells = app.visibleCells
        return VStack(spacing: 2) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: 2) {
                    ForEach(0..<cols, id: \.self) { c in
                        let idx = r * cols + c
                        if idx < cells.count {
                            CellView(cell: cells[idx])
                        } else { Color.black }
                    }
                }
            }
        }.padding(2)
    }
    private func mainLayout(size: CGSize, smallCount: Int) -> AnyView {
        let cells = app.visibleCells
        if size.width >= size.height {
            return AnyView(
                HStack(spacing: 2) {
                    CellView(cell: cells[0]).frame(width: size.width * 0.66)
                    VStack(spacing: 2) {
                        ForEach(1...smallCount, id: \.self) { i in
                            if i < cells.count { CellView(cell: cells[i]) }
                        }
                    }
                }.padding(2)
            )
        }
        let cols = smallCount <= 2 ? 2 : 3
        let rows = Int(ceil(Double(smallCount) / Double(cols)))
        return AnyView(
            VStack(spacing: 2) {
                CellView(cell: cells[0]).frame(height: size.height * 0.52)
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<cols, id: \.self) { c in
                            let idx = 1 + r * cols + c
                            if idx <= smallCount && idx < cells.count { CellView(cell: cells[idx]) } else { Color.clear }
                        }
                    }
                }
            }.padding(2)
        )
    }
    private func dualLayout(size: CGSize) -> AnyView {
        let cells = app.visibleCells
        let smalls = Array(cells.dropFirst(2))
        if size.width >= size.height {
            return AnyView(
                HStack(spacing: 2) {
                    VStack(spacing: 2) { CellView(cell: cells[0]); CellView(cell: cells[1]) }
                        .frame(width: size.width * 0.68)
                    VStack(spacing: 2) {
                        ForEach(smalls) { cell in CellView(cell: cell) }
                    }
                }.padding(2)
            )
        }
        let cols = 2
        let rows = Int(ceil(Double(smalls.count) / Double(cols)))
        return AnyView(
            VStack(spacing: 2) {
                HStack(spacing: 2) { CellView(cell: cells[0]); CellView(cell: cells[1]) }
                    .frame(height: size.height * 0.42)
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<cols, id: \.self) { c in
                            let idx = r * cols + c
                            if idx < smalls.count { CellView(cell: smalls[idx]) } else { Color.clear }
                        }
                    }
                }
            }.padding(2)
        )
    }
}

/// 单格视图：视频 + 顶部信息 + 底部操作条（锁定/声音/喜欢/不喜欢/排除/换一个/同目录/画质/放大）
struct CellView: View {
    @ObservedObject var cell: CellController
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var showControls = true
    @State private var showFolderPicker = false

    private var pref: VideoPreference? { cell.item.map { store.preference($0.pickcode) } }
    private var isAudioSource: Bool {
        let s = app.settings
        if s.audioSourceIndex >= 0 { return s.audioSourceIndex == cell.index }
        if let f = app.focusIndex { return f == cell.index }
        return cell.index == 0
    }
    var body: some View {
        ZStack {
            Color.black
            PlayerLayerView(player: cell.player, videoSize: cell.videoSize, smartAspect: app.settings.smartAspectMode)
            if cell.isLoading { ProgressView().tint(.white) }
            VStack {
                HStack(alignment: .top, spacing: 4) {
                    Text(cell.item?.name ?? cell.status)
                        .font(.caption2).foregroundColor(.white).lineLimit(2)
                        .shadow(radius: 2)
                    Spacer()
                    if !cell.qualityLabel.isEmpty {
                        Text(cell.qualityLabel).font(.caption2).bold().foregroundColor(.white)
                            .padding(.horizontal, 4).background(Color.black.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    if cell.isLocked { Image(systemName: "lock.fill").font(.caption2).foregroundColor(.yellow) }
                }
                Spacer()
                if let item = cell.item, showControls {
                    HStack(spacing: 10) {
                        ctrl(cell.isLocked ? "lock.fill" : "lock.open", active: cell.isLocked) { cell.isLocked.toggle() }
                        ctrl(isAudioSource ? "speaker.wave.2.fill" : "speaker.slash", active: isAudioSource) { app.setAudioSource(cell.index); app.updateAudio() }
                        ctrl("heart.fill", active: pref?.favorite == true) { store.setLikeDislike(item: item, mark: "like") }
                        ctrl("hand.thumbsdown.fill", active: pref?.disliked == true) { store.setLikeDislike(item: item, mark: "dislike") }
                        ctrl("eye.slash.fill", active: pref?.excluded == true) {
                            let nowExcluded = !(pref?.excluded ?? false)
                            store.setMark(pickcode: item.pickcode, snapshot: item.snapshot(), excluded: nowExcluded)
                            if nowExcluded { Task { await app.replaceCell(cell) } }
                        }
                        ctrl("arrow.clockwise") { Task { await app.replaceCell(cell) } }
                        Menu {
                            Button("同目录连播") { Task { await app.enterSameFolder(from: cell) } }
                            Button("加入收藏夹…") { showFolderPicker = true }
                            Button(cell.isPausedByUser ? "播放" : "暂停") { cell.togglePlay() }
                            Button("从头播放") { cell.restart() }
                            if !cell.variants.isEmpty {
                                Menu("画质") {
                                    ForEach(cell.variants) { v in
                                        Button(v.label + (v == cell.selectedVariant ? " ✓" : "")) { cell.switchQuality(v) }
                                    }
                                }
                            }
                            Button(app.focusIndex == cell.index ? "退出放大" : "放大") {
                                app.focusIndex = app.focusIndex == cell.index ? nil : cell.index
                                app.updateAudio()
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle.fill").font(.body).foregroundColor(.white).shadow(radius: 2)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.black.opacity(0.45))
                } else if cell.item == nil {
                    Button("随机一个") { Task { await app.replaceCell(cell) } }
                        .font(.caption).foregroundColor(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.white.opacity(0.25)).clipShape(Capsule())
                    Text(cell.status).font(.caption2).foregroundColor(.white.opacity(0.7)).lineLimit(2).padding(.horizontal, 6)
                }
            }.padding(4)
        }
        .clipped()
        .onTapGesture { showControls.toggle() }
        .sheet(isPresented: $showFolderPicker) {
            if let item = cell.item { AddToFolderSheet(item: item) }
        }
    }
    private func ctrl(_ icon: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body)
                .foregroundColor(active ? .yellow : .white)
                .shadow(radius: 2)
        }
    }
}

struct AddToFolderSheet: View {
    let item: VideoItem
    var body: some View { Text("folder-stub") }
}

struct LayoutSettingsView: View {
    var body: some View { Text("layout-stub") }
}
