import SwiftUI
import AVFoundation

@main
struct MultiView115App: App {
    @StateObject private var app = AppState()
    init() {
        DiagLog.log("App 启动")
        // 画中画与后台播放的前提：启动即把音频会话设为 playback 并激活
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            DiagLog.log("音频会话设置成功：category=playback mode=moviePlayback active=true")
        } catch {
            DiagLog.log("音频会话设置失败：\(error.localizedDescription)")
        }
    }
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(app)
                .environmentObject(app.store)
                .environmentObject(CookieVault.shared)
        }
    }
}
