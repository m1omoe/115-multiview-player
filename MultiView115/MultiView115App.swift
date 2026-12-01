import SwiftUI

@main
struct MultiView115App: App {
    @StateObject private var app = AppState()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(app)
                .environmentObject(app.store)
                .environmentObject(CookieVault.shared)
        }
    }
}
