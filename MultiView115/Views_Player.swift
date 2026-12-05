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
                    CompositeLayerView() // 拼图渲染的样本缓冲层宿主（backing layer 化，v1.2.6）
                    // v1.2.6：拼图模式下拼图表面就是网格区域的可见主表面——格子只叠覆盖层
                    //（透明底 + 点按热区/信息条/菜单）在它之上，格子画面层不渲染（player 照常播，供音频与取帧）
                    layoutContent(size: geo.size, overlayOnly: app.compositePipApplicable)
                }
            }
            .navigationTitle("115多画面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { showExplore = true } label: { Label("随机探索", systemImage: "shuffle") }
                    Spacer()
                    Button {
                        Task { await app.swapAll() }
                    } label: {
                        Label("换一批", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(app.busy)
                    Spacer()
                    Button {
                        Task { await app.startExplore() }
                    } label: {
                        if app.busy { ProgressView() } else { Label("新一轮", systemImage: "arrow.clockwise") }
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

    private func layoutContent(size: CGSize, overlayOnly: Bool) -> AnyView {
        if let focus = app.focusIndex, focus < app.visibleCells.count {
            return AnyView(CellView(cell: app.visibleCells[focus], overlayOnly: false).frame(width: size.width, height: size.height))
        }
        switch app.settings.layoutMode {
        case .grid: return AnyView(gridLayout(size: size, overlayOnly: overlayOnly))
        case .main2: return AnyView(mainLayout(size: size, smallCount: 2, overlayOnly: overlayOnly))
        case .main5: return AnyView(mainLayout(size: size, smallCount: 5, overlayOnly: overlayOnly))
        case .mainDual: return AnyView(dualLayout(size: size, overlayOnly: overlayOnly))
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
    private func gridLayout(size: CGSize, overlayOnly: Bool) -> some View {
        let landscape = size.width >= size.height
        let (cols, rows) = gridDims(landscape: landscape)
        let cells = app.visibleCells
        return VStack(spacing: 2) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: 2) {
                    ForEach(0..<cols, id: \.self) { c in
                        let idx = r * cols + c
                        if idx < cells.count {
                            CellView(cell: cells[idx], overlayOnly: overlayOnly)
                        } else { Color.black }
                    }
                }
            }
        }.padding(2)
    }
    private func mainLayout(size: CGSize, smallCount: Int, overlayOnly: Bool) -> AnyView {
        let cells = app.visibleCells
        if size.width >= size.height {
            // v1.2.11：侧列显式定宽 = 容器宽 − 主格宽 − 间距 − 内边距，一行总宽恰好等于容器宽，
            // 不许侧列按内容理想宽度把整行撑出容器（窄列格的按钮行曾把格子连画面带标题推出屏幕右缘）
            let mainW = size.width * 0.66
            let sideW = max(0, size.width - mainW - 2 - 4)
            return AnyView(
                HStack(spacing: 2) {
                    CellView(cell: cells[0], overlayOnly: overlayOnly).frame(width: mainW)
                    VStack(spacing: 2) {
                        ForEach(1...smallCount, id: \.self) { i in
                            if i < cells.count { CellView(cell: cells[i], overlayOnly: overlayOnly) }
                        }
                    }.frame(width: sideW)
                }.padding(2)
            )
        }
        let cols = smallCount <= 2 ? 2 : 3
        let rows = Int(ceil(Double(smallCount) / Double(cols)))
        return AnyView(
            VStack(spacing: 2) {
                CellView(cell: cells[0], overlayOnly: overlayOnly).frame(height: size.height * 0.52)
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<cols, id: \.self) { c in
                            let idx = 1 + r * cols + c
                            if idx <= smallCount && idx < cells.count { CellView(cell: cells[idx], overlayOnly: overlayOnly) } else { Color.clear }
                        }
                    }
                }
            }.padding(2)
        )
    }
    private func dualLayout(size: CGSize, overlayOnly: Bool) -> AnyView {
        let cells = app.visibleCells
        let smalls = Array(cells.dropFirst(2))
        if size.width >= size.height {
            // v1.2.11：同 mainLayout——右列显式定宽收进容器，一行总宽不得超出容器宽
            let leftW = size.width * 0.68
            let sideW = max(0, size.width - leftW - 2 - 4)
            return AnyView(
                HStack(spacing: 2) {
                    VStack(spacing: 2) { CellView(cell: cells[0], overlayOnly: overlayOnly); CellView(cell: cells[1], overlayOnly: overlayOnly) }
                        .frame(width: leftW)
                    VStack(spacing: 2) {
                        ForEach(smalls) { cell in CellView(cell: cell, overlayOnly: overlayOnly) }
                    }.frame(width: sideW)
                }.padding(2)
            )
        }
        let cols = 2
        let rows = Int(ceil(Double(smalls.count) / Double(cols)))
        return AnyView(
            VStack(spacing: 2) {
                HStack(spacing: 2) { CellView(cell: cells[0], overlayOnly: overlayOnly); CellView(cell: cells[1], overlayOnly: overlayOnly) }
                    .frame(height: size.height * 0.42)
                ForEach(0..<rows, id: \.self) { r in
                    HStack(spacing: 2) {
                        ForEach(0..<cols, id: \.self) { c in
                            let idx = r * cols + c
                            if idx < smalls.count { CellView(cell: smalls[idx], overlayOnly: overlayOnly) } else { Color.clear }
                        }
                    }
                }
            }.padding(2)
        )
    }
}

/// 单格视图：视频 + 顶部信息 + 底部操作条（锁定/声音/喜欢/不喜欢/排除/下一个/画中画/更多：同目录/画质/放大）
struct CellView: View {
    @ObservedObject var cell: CellController
    /// 拼图模式覆盖层形态（v1.2.6）：不渲染本格画面层（拼图表面是可见主表面），只叠透明底 + 信息条/菜单/点按热区
    var overlayOnly: Bool = false
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var showControls = false
    @State private var hideWorkItem: DispatchWorkItem? = nil
    @State private var showFolderPicker = false

    /// 拼图覆盖层形态的实际生效值：画中画目标格（出声/焦点格）例外——它照常渲染自身画面层，
    /// 其常驻单格控制器才能走与单格模式完全相同的已验证路径（v1.2.7 收尾口径）
    private var effectiveOverlayOnly: Bool { overlayOnly && app.pipTargetIndex != cell.index }
    private var pref: VideoPreference? { cell.item.flatMap { store.preference($0.pickcode) } }
    private var isAudioSource: Bool {
        let s = app.settings
        if s.audioSourceIndex >= 0 { return s.audioSourceIndex == cell.index }
        if let f = app.focusIndex { return f == cell.index }
        return cell.index == 0
    }
    var body: some View {
        ZStack {
            if !effectiveOverlayOnly {
                Color.black
                PlayerLayerView(player: cell.player, videoSize: cell.videoSize, smartAspect: app.settings.smartAspectMode,
                                onLayer: { layer in cell.setupPip(layer: layer) })
            }
            if cell.isLoading { ProgressView().tint(.white) }
            VStack {
                topBar
                    .opacity(showControls ? 1 : 0)
                    .allowsHitTesting(showControls)
                Spacer()
                bottomArea
            }.padding(4)
        }
        .clipped()
        .onTapGesture { toggleControls() }
        .onAppear { cell.refreshPipState() }
        .sheet(isPresented: $showFolderPicker) {
            if let item = cell.item { AddToFolderSheet(item: item) }
        }
    }
    private var topBar: some View {
        HStack(alignment: .top, spacing: 4) {
            Text(cell.item?.name ?? cell.status)
                .font(.caption2).foregroundColor(.white).lineLimit(1).truncationMode(.tail)
                .shadow(radius: 2)
            Spacer()
            if !cell.qualityLabel.isEmpty {
                Text(cell.qualityLabel).font(.caption2).bold().foregroundColor(.white)
                    .padding(.horizontal, 4).background(Color.black.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: 3))
            }
            if cell.isLocked { Image(systemName: "lock.fill").font(.caption2).foregroundColor(.yellow) }
        }
    }
    @ViewBuilder
    private var bottomArea: some View {
        if let item = cell.item {
            controlBar(item)
                .opacity(showControls ? 1 : 0)
                .allowsHitTesting(showControls)
        } else if cell.item == nil {
            emptyState
        }
    }
    // MARK: 菜单显隐（默认隐藏，点画面呼出，播放中 3.5 秒无操作自动隐藏；暂停时不自动隐藏）
    private func toggleControls() {
        if showControls { hideControls() } else { revealControls() }
    }
    private func revealControls() {
        showControls = true
        scheduleAutoHide()
    }
    private func hideControls() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        showControls = false
    }
    private func scheduleAutoHide() {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem {
            // 暂停状态下不自动隐藏；到点仍在播才收起
            if !cell.isPausedByUser { showControls = false }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }
    private func controlBar(_ item: VideoItem) -> some View {
        // v1.2.11：按钮行必须完整落在格内——按格可用宽度三档自适应（ViewThatFits 选第一档放得下的）：
        // 标准（间距10/body）→ 紧凑（间距6/callout）→ 极窄（间距3/footnote）。旧实现固定字号间距，
        // 窄格（双主/混合布局的侧列格）里整行理想宽度超过格宽，会把格子连同画面、标题一起撑出屏幕被切。
        ViewThatFits(in: .horizontal) {
            controlRow(item, spacing: 10, font: .body)
            controlRow(item, spacing: 6, font: .callout)
            controlRow(item, spacing: 3, font: .footnote)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(Color.black.opacity(0.45))
        // 操作条内任意点按都重置自动隐藏计时（与按钮自身动作并行，不拦截）
        .simultaneousGesture(TapGesture().onEnded { if showControls { scheduleAutoHide() } })
    }
    private func controlRow(_ item: VideoItem, spacing: CGFloat, font: Font) -> some View {
        HStack(spacing: spacing) {
            ctrl(cell.isLocked ? "lock.fill" : "lock.open", active: cell.isLocked, font: font) { cell.isLocked.toggle() }
            ctrl(isAudioSource ? "speaker.wave.2.fill" : "speaker.slash", active: isAudioSource, font: font) { app.setAudioSource(cell.index); app.updateAudio() }
            ctrl("heart.fill", active: pref?.favorite == true, font: font) { store.setLikeDislike(item: item, mark: "like") }
            ctrl("hand.thumbsdown.fill", active: pref?.disliked == true, font: font) { store.setLikeDislike(item: item, mark: "dislike") }
            ctrl("eye.slash.fill", active: pref?.excluded == true, font: font) {
                let nowExcluded = !(pref?.excluded ?? false)
                store.setMark(pickcode: item.pickcode, snapshot: item.snapshot(), excluded: nowExcluded)
                if nowExcluded { Task { await app.replaceCell(cell) } }
            }
            ctrl("forward.end.fill", font: font) { Task { await app.nextCell(cell) } }
            if app.settings.pipEnabled {
                if app.compositePipApplicable {
                    // 拼图模式+拼图档（v1.2.9）：任意格的画中画按钮都启停拼图 PiP（全部画面拼进一个窗口）
                    ctrl(app.compositePipActiveNow ? "pip.exit" : "pip.enter", active: app.compositePipActiveNow, font: font) { app.toggleCompositePip() }
                        .disabled(!app.compositePipPossible && !app.compositePipActiveNow)
                        .opacity(!app.compositePipPossible && !app.compositePipActiveNow ? 0.35 : 1)
                } else {
                    ctrl(cell.isPipActive ? "pip.exit" : "pip.enter", active: cell.isPipActive, font: font) { cell.togglePip() }
                        .disabled(!cell.isPipPossible && !cell.isPipActive)
                        .opacity(!cell.isPipPossible && !cell.isPipActive ? 0.35 : 1)
                }
            }
            moreMenu(font: font)
        }
    }
    private func moreMenu(font: Font) -> some View {
        Menu {
            Button("同目录连播") { Task { await app.enterSameFolder(from: cell) } }
            Button("加入收藏夹…") { showFolderPicker = true }
            Button(cell.isPausedByUser ? "播放" : "暂停") { cell.togglePlay() }
            Button("从头播放") { cell.restart() }
            qualityMenu
            Button(app.focusIndex == cell.index ? "退出放大" : "放大") {
                app.focusIndex = app.focusIndex == cell.index ? nil : cell.index
                app.updateAudio()
            }
        } label: {
            Image(systemName: "ellipsis.circle.fill").font(font).foregroundColor(.white).shadow(radius: 2)
        }
    }
    private var qualityMenu: some View {
        Menu("画质") {
            Button("原画（直链）" + (cell.isOriginal ? " ✓" : "")) { selectOriginal() }
            if !cell.variants.isEmpty {
                Divider()
                ForEach(cell.variants) { v in
                    Button(v.label + (!cell.isOriginal && v == cell.selectedVariant ? " ✓" : "")) { cell.switchQuality(v) }
                }
            }
        }
    }
    /// 选原画：仅 AVPlayer 可播格式走下载直链；mkv 等不支持格式提示并保持转码流（回落）
    private func selectOriginal() {
        guard let item = cell.item else { return }
        let ext = (item.name as NSString).pathExtension.lowercased()
        guard API115.originalPlayableExt.contains(ext) else {
            app.message = "\(ext.isEmpty ? "该文件" : ext.uppercased() + " 格式")无法直链播原画（AVPlayer 不支持），已回落转码流"
            return
        }
        Task {
            cell.isLoading = true
            defer { cell.isLoading = false }
            do {
                let dl = try await API115.shared.fetchDownloadURL(pickcode: item.pickcode)
                cell.playOriginal(url: dl.url, headers: dl.headers)
            } catch {
                app.message = (error as? LocalizedError)?.errorDescription ?? "原画直链获取失败，已回落转码流"
            }
        }
    }
    private var emptyState: some View {
        VStack(spacing: 4) {
            Button("随机一个") { Task { await app.replaceCell(cell) } }
                .font(.caption).foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color.white.opacity(0.25)).clipShape(Capsule())
            Text(cell.status).font(.caption2).foregroundColor(.white.opacity(0.7)).lineLimit(2).padding(.horizontal, 6)
        }
    }
    private func ctrl(_ icon: String, active: Bool = false, font: Font = .body, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(font)
                .foregroundColor(active ? .yellow : .white)
                .shadow(radius: 2)
        }
    }
}

struct AddToFolderSheet: View {
    let item: VideoItem
    @EnvironmentObject var store: LocalStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List(store.sortedFolders()) { folder in
                Button(folder.name) {
                    store.addToFolder(folderId: folder.folderId, pickcode: item.pickcode, snapshot: item.snapshot())
                    store.save()
                    dismiss()
                }
            }
            .navigationTitle("加入收藏夹")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

struct LayoutSettingsView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("布局模式") {
                    Picker("模式", selection: Binding(
                        get: { app.settings.layoutMode },
                        set: { m in app.updateSettings { $0.layoutMode = m } }
                    )) {
                        ForEach(LayoutMode.allCases, id: \.self) { m in Text(m.label).tag(m) }
                    }.pickerStyle(.segmented)
                    if app.settings.layoutMode == .grid {
                        Picker("格数", selection: Binding(
                            get: { app.settings.layoutCount },
                            set: { v in app.updateSettings { $0.layoutCount = v } }
                        )) {
                            ForEach([2, 4, 6, 9, 12], id: \.self) { n in Text("\(n)格").tag(n) }
                        }.pickerStyle(.segmented)
                    }
                    if app.settings.layoutMode == .mainDual {
                        Stepper("小窗数量：\(app.settings.dualSmallCount)", value: Binding(
                            get: { app.settings.dualSmallCount },
                            set: { v in app.updateSettings { $0.dualSmallCount = v } }
                        ), in: 1...7)
                    }
                }
                Section("播放") {
                    Picker("播完行为", selection: Binding(
                        get: { app.settings.videoEndMode },
                        set: { v in app.updateSettings { $0.videoEndMode = v } }
                    )) {
                        Text("循环本条").tag("loop")
                        Text("自动换下一个").tag("next")
                    }.pickerStyle(.segmented)
                    Toggle("智能宽高比（接近时铺满）", isOn: Binding(
                        get: { app.settings.smartAspectMode },
                        set: { v in app.updateSettings { $0.smartAspectMode = v } }
                    ))
                    Picker("声音来源", selection: Binding(
                        get: { app.settings.audioSourceIndex },
                        set: { v in app.updateSettings { $0.audioSourceIndex = v }; app.updateAudio() }
                    )) {
                        Text("跟随焦点/第一格").tag(-1)
                        ForEach(0..<app.settings.cellCount, id: \.self) { i in Text("第\(i + 1)格").tag(i) }
                    }
                }
                Section {
                    Button("重置本轮去重记录") { app.resetRound() }
                } footer: { Text("重置后，随机探索会重新允许本轮已播过的视频入选。") }
            }
            .navigationTitle("布局与播放")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
