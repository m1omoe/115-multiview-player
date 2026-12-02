import SwiftUI
import WebKit

struct WebLoginView: UIViewRepresentable {
    static let homeURL = URL(string: "https://115.com/")!
    // 桌面 Safari UA：115 对移动 UA 会跳 w.115.com 移动宣传站（siteh5）且白屏，
    // 桌面版首页才带官方登录框（账号/扫码），Cookie 同样落在持久化 DataStore。
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    var url: URL = WebLoginView.homeURL
    @Binding var webView: WKWebView?
    @Binding var progress: Double
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()  // 持久化登录态
        // 115 桌面页自带 viewport 是 user-scalable=no + 无 width，桌面宽版式在手机上
        // 右侧被挤出屏幕、登录按钮点不到且不能缩放。注入脚本改成固定桌面布局宽
        // 1280（整页自动缩到屏幕宽）并允许双指缩放。
        let viewportScript = WKUserScript(source: """
            (function() {
              var m = document.querySelector('meta[name="viewport"]');
              if (!m) { m = document.createElement('meta'); m.name = 'viewport'; document.head.appendChild(m); }
              m.setAttribute('content', 'width=1280, minimum-scale=0.1, maximum-scale=3.0, user-scalable=yes');
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(viewportScript)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = WebLoginView.desktopUserAgent
        wv.navigationDelegate = context.coordinator
        context.coordinator.observeProgress(of: wv)
        DispatchQueue.main.async { webView = wv }
        wv.load(URLRequest(url: url))
        return wv
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.progressObservation?.invalidate()
        uiView.navigationDelegate = nil
    }
    static func harvestCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { cont in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: WebLoginView
        var progressObservation: NSKeyValueObservation?
        init(_ parent: WebLoginView) { self.parent = parent }

        func observeProgress(of webView: WKWebView) {
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    self.parent.progress = wv.estimatedProgress
                    if wv.estimatedProgress >= 1.0 { self.parent.isLoading = false }
                }
            }
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
            parent.loadError = nil
            parent.progress = 0
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            parent.progress = 1.0
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
            parent.loadError = "页面加载失败：\(error.localizedDescription)"
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
            parent.loadError = "页面加载失败：\(error.localizedDescription)"
        }
    }
}

/// 登录页：内嵌115官方网页登录，完成后取 Cookie 校验账号。绝不接触用户密码。
struct LoginSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    @State private var webView: WKWebView? = nil
    @State private var loadProgress: Double = 0
    @State private var isLoading = true
    @State private var loadError: String? = nil
    @State private var checking = false
    @State private var errorText = ""
    var isVerification: Bool = false
    var onDone: (() async -> Void)? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    WebLoginView(webView: $webView, progress: $loadProgress, isLoading: $isLoading, loadError: $loadError)
                    if let loadError = loadError {
                        VStack(spacing: 12) {
                            Text(loadError)
                                .foregroundColor(.red)
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                            Button("重试") { retryLoad() }
                                .buttonStyle(.borderedProminent)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(UIColor.systemBackground))
                    }
                }
                .overlay(alignment: .top) {
                    if isLoading && loadError == nil {
                        ProgressView(value: loadProgress)
                            .progressViewStyle(.linear)
                    }
                }
                if !errorText.isEmpty {
                    Text(errorText).foregroundColor(.red).font(.footnote).padding(8)
                }
                Button {
                    Task { await finish() }
                } label: {
                    if checking { ProgressView() } else { Text(isVerification ? "已完成验证，继续" : "已完成登录").bold() }
                }
                .frame(maxWidth: .infinity).padding()
                .background(Color.accentColor).foregroundColor(.white)
            }
            .navigationTitle(isVerification ? "完成115验证" : "登录115网盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { webView?.reload() }
                }
            }
        }
    }
    private func retryLoad() {
        loadError = nil
        isLoading = true
        if let webView = webView {
            webView.load(URLRequest(url: WebLoginView.homeURL))
        }
    }
    @MainActor
    private func finish() async {
        checking = true; errorText = ""
        let cookies = await WebLoginView.harvestCookies()
        CookieVault.shared.save(from: cookies)
        if isVerification {
            checking = false
            dismiss()
            if let onDone = onDone { await onDone() }
            return
        }
        await app.checkLogin()
        checking = false
        if app.isLoggedIn { dismiss() }
        else { errorText = "还没识别到登录态，请先在网页里完成登录（扫码/账号/短信均可），再点下方按钮" }
    }
}
