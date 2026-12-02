import SwiftUI
import WebKit
import CoreImage

// MARK: - WebView（仅 911 人机验证用）

struct WebLoginView: UIViewRepresentable {
    static let homeURL = URL(string: "https://115.com/")!
    // UA 与全 App 统一为 115 支付宝小程序（alipaymini）UA（CookieVault.userAgent），不留桌面/网页端身份。
    var url: URL = WebLoginView.homeURL
    @Binding var webView: WKWebView?
    @Binding var progress: Double
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()  // 持久化登录态
        // 115 页面自带 viewport 可能是 user-scalable=no + 无 width，宽版式在手机上
        // 右侧会被挤出屏幕且不能缩放。注入脚本改成固定布局宽 1280
        // （整页自动缩到屏幕宽）并允许双指缩放。
        let viewportScript = WKUserScript(source: """
            (function() {
              var m = document.querySelector('meta[name="viewport"]');
              if (!m) { m = document.createElement('meta'); m.name = 'viewport'; document.head.appendChild(m); }
              m.setAttribute('content', 'width=1280, minimum-scale=0.1, maximum-scale=3.0, user-scalable=yes');
            })();
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        cfg.userContentController.addUserScript(viewportScript)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = CookieVault.userAgent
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

// MARK: - 扫码登录（照 SheltonZhu/115driver 的 qrcode 流程移植）

struct QRSession {
    var uid: String
    var time: Int64
    var sign: String
    var content: String  // 二维码原始内容，本地 CoreImage 生成二维码图
}

/// 115 扫码登录接口：qrcodeapi 取 token/轮询状态，passportapi 交换 Cookie。
/// 登录通道用 alipaymini（115生活_支付宝小程序，ssoent=R2）：115driver 的
/// LoginAppAlipayMini = "alipaymini"，p115client 的 p115qrcode 默认 app 也是 alipaymini。
/// token 接口路径段恒为 web（115driver ApiQrcodeToken 常量与 p115qrcode 的 qrcode_token
/// 都写死，与目标 app 无关），app 在交换步绑定。
enum QRLoginAPI {
    // UA 与全 App 统一：115driver 的扫码三步都走客户端级单一 UA（NewRequest 继承客户端头），
    // 本 App 的客户端级 UA 就是 CookieVault.userAgent（支付宝小程序 UA）。
    static let ua = CookieVault.userAgent
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    private static func getJSON(_ url: URL) async throws -> [String: Any] {
        var r = URLRequest(url: url)
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: r)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { throw APIError.badData("扫码接口返回的不是有效 JSON") }
        if let state = dict["state"] as? Int, state != 1 {
            throw APIError.api((dict["message"] as? String) ?? "扫码接口返回 state=\(state)")
        }
        return dict
    }

    static func fetchToken() async throws -> QRSession {
        let dict = try await getJSON(URL(string: "https://qrcodeapi.115.com/api/1.0/web/1.0/token")!)
        guard let d = dict["data"] as? [String: Any],
              let uid = d["uid"] as? String,
              let sign = d["sign"] as? String,
              let content = d["qrcode"] as? String else { throw APIError.badData("二维码 token 缺字段") }
        let time = (d["time"] as? NSNumber)?.int64Value ?? 0
        return QRSession(uid: uid, time: time, sign: sign, content: content)
    }

    /// status: 0 等待扫码 / 1 已扫码 / 2 已确认 / -1 已过期 / -2 已取消
    static func fetchStatus(_ s: QRSession) async throws -> Int {
        var comps = URLComponents(string: "https://qrcodeapi.115.com/get/status/")!
        comps.queryItems = [
            URLQueryItem(name: "uid", value: s.uid),
            URLQueryItem(name: "time", value: String(s.time)),
            URLQueryItem(name: "sign", value: s.sign),
            URLQueryItem(name: "_", value: String(Int(Date().timeIntervalSince1970)))
        ]
        let dict = try await getJSON(comps.url!)
        guard let d = dict["data"] as? [String: Any],
              let status = (d["status"] as? NSNumber)?.intValue else { throw APIError.badData("扫码状态缺字段") }
        return status
    }

    /// 状态 2 后交换登录：POST passportapi .../alipaymini/1.0/login/qrcode，form account=uid&app=alipaymini
    /// （115driver QRCodeLoginWithApp：URL 用 ApiQrcodeLoginWithApp 把 app 拼进路径段，form 同带 app；
    /// p115qrcode 的 qrcode_result 同为 /app/1.0/{app}/1.0/login/qrcode/ 路径口径。）
    /// 返回 data.cookie 里的 UID/CID/SEID/KID，组装成 .115.com 的 HTTPCookie。
    static func exchangeCookies(_ s: QRSession) async throws -> [HTTPCookie] {
        var r = URLRequest(url: URL(string: "https://passportapi.115.com/app/1.0/alipaymini/1.0/login/qrcode")!)
        r.httpMethod = "POST"
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = "account=\(s.uid)&app=alipaymini".data(using: .utf8)
        let (data, resp) = try await session.data(for: r)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { throw APIError.badData("登录交换返回的不是有效 JSON") }
        if let state = dict["state"] as? Int, state != 1 {
            throw APIError.api((dict["message"] as? String) ?? "登录交换返回 state=\(state)")
        }
        guard let d = dict["data"] as? [String: Any],
              let cred = d["cookie"] as? [String: Any] else { throw APIError.badData("登录交换没返回 cookie") }
        var cookies: [HTTPCookie] = []
        for name in ["UID", "CID", "SEID", "KID"] {
            guard let v = cred[name] as? String, !v.isEmpty else { continue }
            let props: [HTTPCookiePropertyKey: Any] = [
                .name: name, .value: v, .domain: ".115.com", .path: "/"
            ]
            if let c = HTTPCookie(properties: props) { cookies.append(c) }
        }
        guard cookies.contains(where: { $0.name == "CID" }) && cookies.contains(where: { $0.name == "SEID" }) else {
            throw APIError.badData("登录交换返回的 cookie 不完整")
        }
        return cookies
    }

    static func qrImage(from string: String, size: CGFloat = 260) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = size / output.extent.width
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 扫码登录页：显示二维码 + 状态文字，轮询节奏照 115driver CLI（3 秒一轮、5 分钟超时）。
struct QRCodeLoginView: View {
    @EnvironmentObject var app: AppState
    var onSuccess: () -> Void
    @State private var qrUIImage: UIImage? = nil
    @State private var statusText = "正在获取二维码…"
    @State private var finished = false

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.white)
                    .frame(width: 280, height: 280)
                    .shadow(radius: 4)
                if let img = qrUIImage {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 260, height: 260)
                } else {
                    ProgressView()
                }
            }
            Text(statusText)
                .font(.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Text("用「115生活」App 扫上面的二维码，并在 App 里确认登录")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
        }
        .task { await run() }
    }

    @MainActor
    private func run() async {
        // 取 token
        let session: QRSession
        do {
            session = try await QRLoginAPI.fetchToken()
        } catch {
            statusText = "二维码获取失败：\(error.localizedDescription)（点右上角刷新重试）"
            return
        }
        qrUIImage = QRLoginAPI.qrImage(from: session.content)
        statusText = "等待扫码…"
        // 轮询：3 秒一轮，最长 5 分钟（115driver CLI 口径）
        let deadline = Date().addingTimeInterval(5 * 60)
        while !Task.isCancelled && Date() < deadline && !finished {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled || finished { return }
            let status: Int
            do {
                status = try await QRLoginAPI.fetchStatus(session)
            } catch {
                continue  // 单次轮询失败不中断，等下一轮
            }
            switch status {
            case 0:
                statusText = "等待扫码…"
            case 1:
                statusText = "已扫码，请在115 App里确认登录"
            case 2:
                await exchange(session)
                return
            case -1:
                statusText = "二维码已过期，点右上角刷新重新获取"
                return
            case -2:
                statusText = "已在115 App里取消，点右上角刷新重新获取"
                return
            default:
                break
            }
        }
        if !finished && !Task.isCancelled {
            statusText = "二维码已过期，点右上角刷新重新获取"
        }
    }

    @MainActor
    private func exchange(_ session: QRSession) async {
        statusText = "已确认，正在登录…"
        do {
            let cookies = try await QRLoginAPI.exchangeCookies(session)
            CookieVault.shared.replaceAll(cookies)
            await app.checkLogin()
            if app.isLoggedIn {
                finished = true
                statusText = "登录成功"
                onSuccess()
            } else {
                statusText = "登录校验未通过，点右上角刷新重试"
            }
        } catch {
            statusText = "登录失败：\(error.localizedDescription)（点右上角刷新重试）"
        }
    }
}

// MARK: - 登录 Sheet（默认扫码；isVerification 时走 WebView 验证）

/// 登录页：默认二维码接口登录（不碰密码）；911 验证时才用内嵌网页过验证。
struct LoginSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    @State private var webView: WKWebView? = nil
    @State private var loadProgress: Double = 0
    @State private var isLoading = true
    @State private var loadError: String? = nil
    @State private var checking = false
    @State private var errorText = ""
    @State private var qrSessionKey = UUID()
    var isVerification: Bool = false
    var onDone: (() async -> Void)? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isVerification {
                    verificationBody
                } else {
                    QRCodeLoginView { dismiss() }
                        .id(qrSessionKey)
                }
                if !errorText.isEmpty {
                    Text(errorText).foregroundColor(.red).font(.footnote).padding(8)
                }
                if isVerification {
                    Button {
                        Task { await finish() }
                    } label: {
                        if checking { ProgressView() } else { Text("已完成验证，继续").bold() }
                    }
                    .frame(maxWidth: .infinity).padding()
                    .background(Color.accentColor).foregroundColor(.white)
                }
            }
            .navigationTitle(isVerification ? "完成115验证" : "登录115网盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") {
                        if isVerification { webView?.reload() }
                        else { qrSessionKey = UUID() }
                    }
                }
            }
        }
    }

    private var verificationBody: some View {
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
        checking = false
        dismiss()
        if let onDone = onDone { await onDone() }
    }
}
