import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 系统分享面板（导出诊断日志用）
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var store: LocalStore
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var importReplace = false
    @State private var pendingImport: BackupFile? = nil
    @State private var showImportConfirm = false
    @State private var statusText = ""
    @State private var showLogoutConfirm = false
    @State private var showDiagShare = false

    var body: some View {
        NavigationStack {
            Form {
                Section("账号") {
                    LabeledContent("115账号ID", value: app.accountId.isEmpty ? "—" : app.accountId)
                    LabeledContent("登录态", value: app.isLoggedIn ? "已登录（网页Cookie）" : "未登录")
                    Button("重新打开登录页") { app.showLogin = true }
                    Button("退出登录", role: .destructive) { showLogoutConfirm = true }
                }
                Section(header: Text("画中画"), footer: Text("开：切到其他App或回主屏时自动以画中画继续播；每格菜单里也能手动开。拼图：全部画面拼成一张图一起送进画中画（iOS 同时只许一个画中画窗口）；单格：只送出声的那格。关：自动与手动都停用，已在画中画里的不会被强行关掉。")) {
                    Toggle("画中画", isOn: Binding(
                        get: { app.settings.pipEnabled },
                        set: { v in app.updateSettings { $0.pipEnabled = v } }
                    ))
                    Picker("模式", selection: Binding(
                        get: { app.settings.pipMode },
                        set: { v in app.updateSettings { $0.pipMode = v } }
                    )) {
                        Text("单格").tag(PipMode.single)
                        Text("拼图").tag(PipMode.mosaic)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!app.settings.pipEnabled)
                }
                Section(header: Text("数据备份"), footer: Text("格式与油猴脚本一致（115-multiview-player-backup v1），可与脚本互导。包含收藏夹、标记、筛选方案、设置与最近目录。")) {
                    Button("导出备份 JSON") { showExporter = true }
                    Button("导入备份 JSON…") { showImporter = true }
                    if !statusText.isEmpty { Text(statusText).font(.footnote).foregroundColor(.secondary) }
                }
                Section(header: Text("本地数据"), footer: Text("标记 \(store.data.preferences.count) 条 · 收藏夹 \(store.data.favoriteFolders.count) 个 · 方案 \(store.data.profiles.count) 个。数据按账号隔离保存在本机。")) {
                    Button("清除全部排除标记") { store.clearExclusions() }
                    Button("清除最近目录") { store.clearRecent() }
                }
                Section(header: Text("诊断日志"), footer: Text("记录画中画路由、拼图管线与单格控制器状态（不含账号与登录信息）。画中画等功能出问题时，导出日志发回即可定位。")) {
                    Button("导出日志（分享）") {
                        DiagLog.shared.flush()
                        showDiagShare = true
                    }
                    Button("清除日志", role: .destructive) { DiagLog.shared.clear() }
                }
                Section(header: Text("关于"), footer: Text("播放走115官方 m3u8 HLS 流 + AVPlayer 硬解（VideoToolbox）。登录在115官方网页完成，本App不收集、不保存你的账号密码。未转码完成的视频没有 m3u8 流，脚本与本App都无法播放。")) {
                    LabeledContent("版本", value: "1.0 （复刻脚本 v2.0.24）")
                    LabeledContent("最低系统", value: "iOS 17")
                }
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showDiagShare) {
                ActivityView(items: [DiagLog.fileURL])
            }
            .alert("退出登录？", isPresented: $showLogoutConfirm) {
                Button("退出", role: .destructive) { app.logout() }
                Button("取消", role: .cancel) {}
            } message: { Text("将清除本机保存的115登录Cookie（本地收藏与标记不会删除）。") }
            .fileExporter(isPresented: $showExporter, document: exportDocument(), contentType: .json, defaultFilename: "115-multiview-backup.json") { result in
                if case .failure(let e) = result { statusText = "导出失败：\(e.localizedDescription)" }
                else { statusText = "备份已导出" }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
                do {
                    let url = try result.get()
                    guard url.startAccessingSecurityScopedResource() else { return }
                    defer { url.stopAccessingSecurityScopedResource() }
                    let raw = try Data(contentsOf: url)
                    guard raw.count <= 5 * 1024 * 1024 else { statusText = "备份文件超过5MB上限"; return }
                    let backup = try JSONDecoder().decode(BackupFile.self, from: raw)
                    guard backup.format == "115-multiview-player-backup" else { statusText = "不是115多画面播放器的备份文件"; return }
                    pendingImport = backup
                    showImportConfirm = true
                } catch { statusText = "导入失败：\(error.localizedDescription)" }
            }
            .alert("导入备份", isPresented: $showImportConfirm) {
                Button("合并导入") { doImport(replace: false) }
                Button("覆盖导入", role: .destructive) { doImport(replace: true) }
                Button("取消", role: .cancel) {}
            } message: { Text("合并：保留现有数据并补入备份；覆盖：先清空本账号的收藏/标记/方案再导入。") }
        }
    }
    private func exportDocument() -> BackupDocument {
        let backup = store.makeBackup(roundNumber: app.roundNumber, used: Array(app.usedPickcodes), failed: Array(app.failedPickcodes))
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return BackupDocument(data: (try? enc.encode(backup)) ?? Data())
    }
    @MainActor
    private func doImport(replace: Bool) {
        guard let backup = pendingImport else { return }
        let round = store.importBackup(backup, replace: replace)
        if let r = round {
            app.usedPickcodes = Set(r.usedPickcodes)
            app.failedPickcodes = Set(r.failedPickcodes)
            app.roundNumber = r.roundNumber
        }
        app.applyLayoutSettings()
        statusText = replace ? "已覆盖导入备份" : "已合并导入备份"
        pendingImport = nil
    }
}
