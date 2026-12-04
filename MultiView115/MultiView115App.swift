import SwiftUI
import AVFoundation

@main
struct MultiView115App: App {
    @StateObject private var app = AppState()
    init() {
        // 画中画与后台播放的前提：启动即把音频会话设为 playback 并激活
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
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
