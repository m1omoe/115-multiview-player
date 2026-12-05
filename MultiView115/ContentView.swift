import SwiftUI

struct ContentView: View {
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab = 0
    var body: some View {
        Group {
            if app.isLoggedIn {
                TabView(selection: $tab) {
                    PlayerView()
                        .tabItem { Label("播放器", systemImage: "rectangle.grid.2x2.fill") }.tag(0)
                    BrowseView()
                        .tabItem { Label("浏览", systemImage: "folder") }.tag(1)
                    FavoritesView()
                        .tabItem { Label("收藏", systemImage: "heart") }.tag(2)
                    SettingsView()
                        .tabItem { Label("设置", systemImage: "gearshape") }.tag(3)
                }
            } else {
                VStack(spacing: 20) {
                    Image(systemName: "play.rectangle.on.rectangle")
                        .font(.system(size: 56)).foregroundColor(.accentColor)
                    Text("115多画面").font(.largeTitle).bold()
                    Text("随机探索 · 多画面同播 · 硬解播放\n登录使用115官方网页，本App不碰你的密码")
                        .multilineTextAlignment(.center).foregroundColor(.secondary)
                    Button {
                        app.showLogin = true
                    } label: {
                        Text("登录115网盘").bold().frame(maxWidth: .infinity).padding()
                    }
                    .background(Color.accentColor).foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 40)
                }
                .padding()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in app.handleScenePhase(newPhase) }
        .sheet(isPresented: $app.showLogin) {
            LoginSheet(isVerification: false)
        }
        .sheet(isPresented: $app.showVerification) {
            LoginSheet(isVerification: true) { await app.onVerificationDone() }
        }
        .task { await app.checkLogin() }
    }
}
