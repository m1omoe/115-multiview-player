import Foundation
import Combine
import WebKit

enum APIError: Error, LocalizedError {
    case needsVerification(String)
    case api(String)
    case http(Int)
    case badData(String)
    case notLoggedIn
    var errorDescription: String? {
        switch self {
        case .needsVerification(let m): return m
        case .api(let m): return m
        case .http(let c): return "请求失败（HTTP \(c)）"
        case .badData(let m): return m
        case .notLoggedIn: return "尚未登录115"
        }
    }
    var isVerification: Bool { if case .needsVerification = self { return true }; return false }
}

struct CookieDTO: Codable {
    var name: String; var value: String; var domain: String; var path: String
    var expires: Double?; var secure: Bool
    func toCookie() -> HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path.isEmpty ? "/" : path
        ]
        if let e = expires { props[.expires] = Date(timeIntervalSince1970: e) }
        if secure { props[.secure] = "TRUE" }
        return HTTPCookie(properties: props)
    }
    init(_ c: HTTPCookie) {
        name = c.name; value = c.value; domain = c.domain; path = c.path
        expires = c.expiresDate?.timeIntervalSince1970; secure = c.isSecure
    }
}

/// 管理 WKWebView 登录 Cookie，并为原生请求提供 Cookie 头。
final class CookieVault: ObservableObject {
    static let shared = CookieVault()
    @Published var cookies: [CookieDTO] = []
    private let key = "cookies115.v1"
    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([CookieDTO].self, from: data) {
            cookies = saved.filter { ($0.expires ?? .greatestFiniteMagnitude) > Date().timeIntervalSince1970 }
        }
    }
    var hasLoginCookies: Bool { cookies.contains { $0.name.uppercased().contains("CID") || $0.name.uppercased().contains("SEID") || $0.domain.contains("115.com") } && !cookies.isEmpty }
    var headerValue: String { cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
    func save(from webCookies: [HTTPCookie]) {
        let filtered = webCookies.filter { $0.domain.contains("115.com") || $0.domain.contains("115vod.com") || $0.domain.contains("anxia.com") }
        var byKey: [String: CookieDTO] = [:]
        for c in cookies { byKey[c.name + "|" + c.domain] = c }
        for c in filtered { let d = CookieDTO(c); byKey[d.name + "|" + d.domain] = d }
        cookies = Array(byKey.values)
        persist()
    }
    func replaceAll(_ list: [HTTPCookie]) { cookies = list.map(CookieDTO.init); persist() }
    func clear() { cookies = []; UserDefaults.standard.removeObject(forKey: key) }
    private func persist() {
        if let data = try? JSONEncoder().encode(cookies) { UserDefaults.standard.set(data, forKey: key) }
    }
    // 115 支付宝小程序（alipaymini）UA：iPhone Safari 基串 + AlipayClient/10.5.0 AlipayMiniProgram/1.0，
    // 与扫码登录 app=alipaymini 配套的 UA 口径（开源 115 工具 subtitle-finder 的 QR_USER_AGENTS[alipaymini]）。
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1 AlipayClient/10.5.0 AlipayMiniProgram/1.0"
}

/// 115 接口客户端：与脚本 N115DataAdapter 同源同参数。
final class API115 {
    static let shared = API115()
    private let webapi = "https://webapi.115.com"
    private var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    func makeRequest(url: URL, method: String = "GET", body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        r.setValue(CookieVault.userAgent, forHTTPHeaderField: "User-Agent")
        let ck = CookieVault.shared.headerValue
        if !ck.isEmpty { r.setValue(ck, forHTTPHeaderField: "Cookie") }
        if let body = body {
            r.httpBody = body
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    func fetchJSON(_ request: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await session.data(for: request)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { throw APIError.badData("115 接口返回的不是有效 JSON") }
        try checkState(dict)
        return dict
    }
    func fetchText(_ request: URLRequest) async throws -> String {
        let (data, resp) = try await session.data(for: request)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
    private func checkState(_ payload: [String: Any]) throws {
        let state = payload["state"] as? Bool
        if state == true { return }
        let code = intVal(payload["code"] ?? payload["errno"] ?? payload["errNo"])
        if code == 911 { throw APIError.needsVerification("115 要求人机验证，请先在115网页完成验证后重试") }
        let msg = (payload["error"] as? String) ?? (payload["msg"] as? String) ?? (payload["message"] as? String) ?? "115 接口请求失败"
        // 未登录时 115 常返回 state=false 且要求登录/验证
        if msg.contains("登录") || msg.contains("验证") { throw APIError.needsVerification(msg) }
        throw APIError.api(String(msg.prefix(180)))
    }

    // MARK: helpers
    func intVal(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }
    func int64Val(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }
    private func str(_ v: Any?) -> String { (v as? String) ?? (v as? NSNumber).map { $0.stringValue } ?? "" }

    private func normalizeRecord(_ item: [String: Any], currentCid: String, pathSegments: [(String, String)]) -> (video: VideoItem?, folder: FolderItem?) {
        let basePath = pathSegments.map { $0.1 }
        if item["fid"] != nil {
            let fid = str(item["fid"]); guard !fid.isEmpty else { return (nil, nil) }
            let name = str(item["n"] ?? item["name"]); guard !name.isEmpty else { return (nil, nil) }
            let pc = str(item["pc"] ?? item["pick_code"] ?? item["pickcode"])
            let isVideo = intVal(item["iv"]) == 1 || Self.videoExt.contains((item["ico"] as? String ?? "").lowercased()) || name.range(of: #"\.(mp4|mkv|avi|mov|wmv|flv|webm|m4v|ts|m2ts|mts|mpg|mpeg|rmvb|rm|3gp|vob|iso)$"#, options: [.regularExpression, .caseInsensitive]) != nil
            let parent = str(item["cid"]).isEmpty ? currentCid : str(item["cid"])
            let segs = (pathSegments.last?.0 == parent) ? basePath : []
            let path = "/" + (segs + [name]).joined(separator: "/")
            let v = VideoItem(id: fid, parentId: parent, name: name, pickcode: pc, sizeBytes: int64Val(item["s"]), path: path, isVideo: isVideo, pathParentUnknown: item["cid"] == nil)
            return (v, nil)
        }
        if item["cid"] != nil && item["pid"] != nil {
            let cid = str(item["cid"]); let name = str(item["n"] ?? item["name"])
            guard !cid.isEmpty, cid != "0", !name.isEmpty else { return (nil, nil) }
            let path = "/" + (basePath + [name]).joined(separator: "/")
            return (nil, FolderItem(id: cid, parentId: str(item["pid"]), name: name, path: path))
        }
        return (nil, nil)
    }
    static let videoExt: Set<String> = ["mp4","mkv","avi","mov","wmv","flv","webm","m4v","ts","m2ts","mts","mpg","mpeg","rmvb","rm","3gp","vob","iso"]
    private func pathSegments(_ payload: [String: Any]) -> [(String, String)] {
        guard let arr = payload["path"] as? [[String: Any]] else { return [] }
        return arr.compactMap { seg in
            let cid = str(seg["cid"]); let name = str(seg["name"])
            return (cid == "0" || name.isEmpty) ? nil : (cid, name)
        }
    }
    private func url(_ base: String, _ params: [(String, String)]) -> URL {
        var c = URLComponents(string: base)!
        c.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) }
        return c.url!
    }
    private func sizeParams(_ f: ExploreFilters) -> [(String, String)] {
        var p: [(String, String)] = []
        if let mn = f.minSizeBytes { p.append(("min_size", String(mn))) }
        if let mx = f.maxSizeBytes { p.append(("max_size", String(mx))) }
        return p
    }

    // MARK: 账号识别 /offine/downpath（脚本原文拼写即 offine）
    func resolveAccountId() async throws -> String {
        let payload = try await fetchJSON(makeRequest(url: URL(string: webapi + "/offine/downpath")!))
        guard let data = payload["data"] as? [[String: Any]], let first = data.first else {
            throw APIError.api("115未返回当前账号标识")
        }
        let uid = str(first["user_id"])
        guard !uid.isEmpty else { throw APIError.api("115未返回当前账号标识") }
        return uid
    }

    // MARK: 随机取样（type=4, limit=1）
    struct RandomResult { var count: Int; var item: VideoItem? }
    func readRandomVideo(cid: String, offset: Int, recursive: Bool, filters: ExploreFilters) async throws -> RandomResult {
        var params: [(String, String)] = [
            ("aid", "1"), ("cid", cid), ("cur", recursive ? "0" : "1"),
            ("type", "4"), ("show_dir", "0"), ("count_folders", "0"),
            ("record_open_time", "0"), ("o", "user_ptime"), ("asc", "0"),
            ("custom_order", "2"), ("limit", "1"), ("offset", String(offset))
        ]
        params += sizeParams(filters)
        let payload = try await fetchJSON(makeRequest(url: url(webapi + "/files", params)))
        guard let count = intVal(payload["count"]) else { throw APIError.api("115 未能确认视频总数或随机位置，请重试") }
        let data = payload["data"] as? [[String: Any]] ?? []
        var item: VideoItem? = nil
        if let row = data.first {
            let (v, _) = normalizeRecord(row, currentCid: cid, pathSegments: pathSegments(payload))
            if let v = v, v.isVideo { item = v }
        }
        return RandomResult(count: count, item: item)
    }
    func readSearchedVideo(keyword: String, cid: String, offset: Int, recursive: Bool, filters: ExploreFilters) async throws -> RandomResult {
        var params: [(String, String)] = [
            ("aid", "1"), ("cid", cid), ("cur", recursive ? "0" : "1"),
            ("type", "4"), ("show_dir", "0"), ("search_value", keyword),
            ("limit", "1"), ("offset", String(offset))
        ]
        params += sizeParams(filters)
        let payload = try await fetchJSON(makeRequest(url: url(webapi + "/files/search", params)))
        guard let rawCount = intVal(payload["count"]) else { throw APIError.api("115 未能确认关键词搜索结果，请重试") }
        let data = payload["data"] as? [[String: Any]] ?? []
        var item: VideoItem? = nil
        if let row = data.first {
            let (v, _) = normalizeRecord(row, currentCid: cid, pathSegments: pathSegments(payload))
            if let v = v, v.isVideo { item = v }
        }
        return RandomResult(count: min(10000, rawCount), item: item) // 网页搜索只服务前 10000 条
    }

    // MARK: 目录分页（浏览）
    struct DirPage { var count: Int; var folders: [FolderItem]; var videos: [VideoItem]; var files: [VideoItem]; var segments: [(String, String)] }
    func readDirectory(cid: String, offset: Int, limit: Int = 100) async throws -> DirPage {
        let params: [(String, String)] = [
            ("aid", "1"), ("cid", cid), ("cur", "1"), ("show_dir", "1"), ("nf", "1"),
            ("count_folders", "0"), ("record_open_time", "0"), ("o", "user_ptime"), ("asc", "0"),
            ("limit", String(limit)), ("offset", String(offset))
        ]
        let payload = try await fetchJSON(makeRequest(url: url(webapi + "/files", params)))
        let count = intVal(payload["count"]) ?? 0
        let segs = pathSegments(payload)
        var folders: [FolderItem] = []; var videos: [VideoItem] = []; var files: [VideoItem] = []
        for row in (payload["data"] as? [[String: Any]] ?? []) {
            let (v, f) = normalizeRecord(row, currentCid: cid, pathSegments: segs)
            if let f = f { folders.append(f) }
            else if let v = v { if v.isVideo { videos.append(v) } else { files.append(v) } }
        }
        return DirPage(count: count, folders: folders, videos: videos, files: files, segments: segs)
    }
    func searchPage(keyword: String, cid: String, offset: Int, limit: Int = 100) async throws -> DirPage {
        let params: [(String, String)] = [
            ("aid", "1"), ("cid", cid), ("cur", "0"), ("show_dir", "1"),
            ("search_value", keyword), ("limit", String(limit)), ("offset", String(offset))
        ]
        let payload = try await fetchJSON(makeRequest(url: url(webapi + "/files/search", params)))
        let count = intVal(payload["count"]) ?? 0
        var folders: [FolderItem] = []; var videos: [VideoItem] = []; var files: [VideoItem] = []
        for row in (payload["data"] as? [[String: Any]] ?? []) {
            let (v, f) = normalizeRecord(row, currentCid: cid, pathSegments: [])
            if let f = f { folders.append(f) }
            else if let v = v { if v.isVideo { videos.append(v) } else { files.append(v) } }
        }
        return DirPage(count: count, folders: folders, videos: videos, files: files, segments: [])
    }
    /// 取视频所在文件夹的完整路径（同目录模式/补全路径用）
    func readVideoFolder(parentId: String) async throws -> [(String, String)] {
        let params: [(String, String)] = [
            ("aid", "1"), ("cid", parentId), ("cur", "1"), ("show_dir", "1"),
            ("count_folders", "0"), ("record_open_time", "0"), ("limit", "1"), ("offset", "0")
        ]
        let payload = try await fetchJSON(makeRequest(url: url(webapi + "/files", params)))
        let segs = pathSegments(payload)
        guard segs.last?.0 == parentId else { throw APIError.api("115 未返回该视频所在文件夹的路径") }
        return segs
    }

    // MARK: 回收站删除（脚本 /rb/delete: pid + fid[0] + ignore_warn=1）
    func recycleDelete(item: VideoItem) async throws {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "pid", value: item.parentId),
            URLQueryItem(name: "fid[0]", value: item.id),
            URLQueryItem(name: "ignore_warn", value: "1")
        ]
        let body = comps.percentEncodedQuery?.data(using: .utf8)
        let payload = try await fetchJSON(makeRequest(url: URL(string: webapi + "/rb/delete")!, method: "POST", body: body))
        _ = payload
    }

    // MARK: m3u8 取流与画质档解析（对应脚本 chooseSource）
    struct Variant: Identifiable, Equatable {
        var url: URL; var height: Int; var bandwidth: Int; var label: String
        var id: String { url.absoluteString }
    }
    func fetchVariants(pickcode: String) async throws -> [Variant] {
        let u = URL(string: "https://115.com/api/video/m3u8/\(pickcode).m3u8")!
        let text = try await fetchText(makeRequest(url: u))
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.hasPrefix("#EXTM3U") else {
            if clean.contains("验证") || clean.contains("登录") { throw APIError.needsVerification("取流被115验证拦截，请完成验证后重试") }
            throw APIError.api(String(clean.prefix(120)))
        }
        let lines = clean.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let nameMap: [String: Int] = ["3G": 360, "SD": 480, "HD": 720, "UD": 1080, "BD": 2160, "YH": 9999]
        var variants: [Variant] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var j = i + 1
                while j < lines.count && (lines[j].isEmpty || lines[j].hasPrefix("#")) { j += 1 }
                if j < lines.count, let vu = URL(string: lines[j], relativeTo: u)?.absoluteURL {
                    var height = 0
                    if let m = line.range(of: #"RESOLUTION=\d+x(\d+)"#, options: .regularExpression) {
                        let s = line[m]; if let h = s.split(separator: "x").last { height = Int(h) ?? 0 }
                    }
                    var name = ""
                    if let r1 = line.range(of: "NAME=\"") {
                        let rest = line[r1.upperBound...]
                        if let end = rest.firstIndex(of: "\"") { name = String(rest[..<end]) }
                    }
                    if height == 0, let mapped = nameMap[name] { height = mapped }
                    var bw = Int.max
                    if let m = line.range(of: #"BANDWIDTH=(\d+)"#, options: .regularExpression) {
                        bw = Int(line[m].split(separator: "=").last ?? "") ?? Int.max
                    }
                    let label = height == 9999 ? "原画" : (height > 0 ? "\(height)P" : "默认")
                    variants.append(Variant(url: vu, height: height, bandwidth: bw, label: label))
                }
                i = j
            }
            i += 1
        }
        if variants.isEmpty {
            // 单码率播放列表
            if lines.contains(where: { $0.hasPrefix("#EXTINF:") || $0.hasPrefix("#EXT-X-TARGETDURATION:") }) {
                return [Variant(url: u, height: 0, bandwidth: 0, label: "默认画质")]
            }
            throw APIError.api("播放列表为空，视频可能尚未完成转码")
        }
        return variants.sorted { $0.height < $1.height }
    }
    /// 按脚本思路选档：大窗最高档；小窗 cap（多格更低）
    static func pickVariant(_ variants: [Variant], isMain: Bool, cellCount: Int) -> Variant? {
        guard !variants.isEmpty else { return nil }
        if isMain { return variants.max(by: { $0.height < $1.height }) }
        let cap = cellCount >= 9 ? 480 : 720
        let under = variants.filter { $0.height > 0 && $0.height <= cap }
        if let best = under.max(by: { $0.height < $1.height }) { return best }
        return variants.min(by: { $0.height < $1.height })
    }

    // MARK: 原画直链（proapi downurl + m115 加解密，移植自 SheltonZhu/115driver，AList 115 驱动同源实现）
    /// AVPlayer（AVFoundation）可直接播放的原文件格式；其余格式选原画时回落 m3u8 转码流
    static let originalPlayableExt: Set<String> = ["mp4", "m4v", "mov", "3gp"]
    struct DownloadLink { var url: URL; var headers: [String: String] }
    func fetchDownloadURL(pickcode: String) async throws -> DownloadLink {
        guard !pickcode.isEmpty else { throw APIError.api("该条目缺少 pickcode，无法取原画直链") }
        let key = M115.generateKey()
        let payload = try JSONSerialization.data(withJSONObject: ["pickcode": pickcode])
        let encoded = M115.encode(payload, key: key)
        let t = Int(Date().timeIntervalSince1970)
        let u = URL(string: "https://proapi.115.com/app/chrome/downurl?t=\(t)")!
        let body = ("data=" + M115.formEscape(encoded)).data(using: .utf8)
        let resp = try await fetchJSON(makeRequest(url: u, method: "POST", body: body))
        guard let dataStr = resp["data"] as? String, !dataStr.isEmpty else {
            throw APIError.api("115 未返回直链数据")
        }
        let plain = try M115.decode(dataStr, key: key)
        guard let obj = try? JSONSerialization.jsonObject(with: plain),
              let dict = obj as? [String: Any],
              let first = dict.values.first as? [String: Any],
              let urlDict = first["url"] as? [String: Any],
              let urlStr = urlDict["url"] as? String,
              let dl = URL(string: urlStr) else {
            throw APIError.badData("直链数据解析失败")
        }
        // 直链与取链时的 UA/Cookie 绑定（AList 驱动同样把 Cookie 回填到下载头）
        let headers: [String: String] = [
            "Referer": "https://115.com/",
            "User-Agent": CookieVault.userAgent,
            "Cookie": CookieVault.shared.headerValue
        ]
        return DownloadLink(url: dl, headers: headers)
    }
}

/// 115 m115 加解密：随机 16B 密钥 + 双层 XOR 变换 + RSA-1024（e=65537）分块，逐行对应 115driver 的 pkg/crypto/m115。
enum M115 {
    private static let modulusHex = "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021"
        + "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633"
        + "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1"
        + "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"
    private static let keyLength = 128
    private static let xorKeySeed: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a, 0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4, 0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86, 0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd, 0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e, 0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34, 0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59, 0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77, 0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b, 0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
    ]
    private static let xorClientKey: [UInt8] = [0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46]

    static func generateKey() -> [UInt8] {
        (0..<16).map { _ in UInt8.random(in: 0...255) }
    }
    static func formEscape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
    private static func xorDeriveKey(seed: [UInt8], size: Int) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            key[i] = (seed[i] &+ xorKeySeed[size * i]) ^ xorKeySeed[size * (size - i - 1)]
        }
        return key
    }
    private static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
        let mod = data.count % 4
        if mod > 0 { for i in 0..<mod { data[i] ^= key[i % key.count] } }
        for i in mod..<data.count { data[i] ^= key[(i - mod) % key.count] }
    }
    static func encode(_ input: Data, key: [UInt8]) -> String {
        var buf: [UInt8] = key + [UInt8](input)
        var tail = Array(buf[16...])
        xorTransform(&tail, key: xorDeriveKey(seed: key, size: 4))
        tail.reverse()
        xorTransform(&tail, key: xorClientKey)
        buf = key + tail
        return rsaEncrypt(buf).base64EncodedString()
    }
    static func decode(_ input: String, key: [UInt8]) throws -> Data {
        guard let raw = Data(base64Encoded: input) else { throw APIError.badData("直链数据 base64 解码失败") }
        let data = rsaDecrypt([UInt8](raw))
        guard data.count > 16 else { throw APIError.badData("直链数据长度异常") }
        var out = Array(data[16...])
        xorTransform(&out, key: xorDeriveKey(seed: Array(data[0..<16]), size: 12))
        out.reverse()
        xorTransform(&out, key: xorDeriveKey(seed: key, size: 4))
        return Data(out)
    }
    // MARK: RSA 原始运算（模幂，公钥指数 65537；加解密同走公钥运算，与 Go 版一致）
    private static func rsaEncrypt(_ input: [UInt8]) -> Data {
        var out: [UInt8] = []
        var rest = input
        let sliceMax = keyLength - 11
        while !rest.isEmpty {
            let n = min(sliceMax, rest.count)
            let chunk = Array(rest[..<n])
            rest = Array(rest[n...])
            let padSize = keyLength - chunk.count - 3
            var block = [UInt8](repeating: 0, count: keyLength)
            block[0] = 0; block[1] = 2
            for i in 0..<padSize { block[2 + i] = UInt8.random(in: 1...255) }
            block[padSize + 2] = 0
            for i in 0..<chunk.count { block[padSize + 3 + i] = chunk[i] }
            let enc = modPow(block)
            if enc.count < keyLength { out += [UInt8](repeating: 0, count: keyLength - enc.count) }
            out += enc
        }
        return Data(out)
    }
    private static func rsaDecrypt(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var rest = input
        while !rest.isEmpty {
            let n = min(keyLength, rest.count)
            let chunk = Array(rest[..<n])
            rest = Array(rest[n...])
            let plain = modPow(chunk)  // 最小长度大端字节（去前导零，与 big.Int.Bytes() 一致）
            if let idx = plain.indices.first(where: { $0 > 0 && plain[$0] == 0 }) {
                out += plain[(idx + 1)...]
            }
        }
        return out
    }
    /// 返回 m^65537 mod N 的最小长度大端结果（与 big.Int.Bytes() 一致）
    private static func modPow(_ bytes: [UInt8]) -> [UInt8] {
        let modulus = BigU(bigEndian: hexBytes(modulusHex))
        let base = BigU(bigEndian: bytes)
        var result = BigU(one: true)
        var bit = 16
        while bit >= 0 {
            result = BigU.mod(BigU.mul(result, result), modulus)
            if (0x10001 >> bit) & 1 == 1 {
                result = BigU.mod(BigU.mul(result, base), modulus)
            }
            bit -= 1
        }
        return result.bigEndianBytes()
    }
    private static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }
}

/// 最小大数（小端 UInt32 字数组）：仅供 1024 位 RSA 模幂用
struct BigU {
    var w: [UInt32]
    init(one: Bool) { w = one ? [1] : [0] }
    init(bigEndian bytes: [UInt8]) {
        var words: [UInt32] = []
        var i = bytes.count
        while i > 0 {
            var v: UInt32 = 0
            for k in 0..<4 {
                v <<= 8
                if i - 4 + k >= 0 { v |= UInt32(bytes[i - 4 + k]) }
            }
            words.append(v)
            i -= 4
        }
        w = words.isEmpty ? [0] : words
        trim()
    }
    func bigEndianBytes() -> [UInt8] {
        var out: [UInt8] = []
        for word in w.reversed() {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        while out.count > 1 && out[0] == 0 { out.removeFirst() }
        return out
    }
    mutating func trim() { while w.count > 1 && w[w.count - 1] == 0 { w.removeLast() } }
    static func cmp(_ a: BigU, _ b: BigU) -> Int {
        var x = a; var y = b; x.trim(); y.trim()
        if x.w.count != y.w.count { return x.w.count < y.w.count ? -1 : 1 }
        var i = x.w.count - 1
        while i >= 0 {
            if x.w[i] != y.w[i] { return x.w[i] < y.w[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }
    static func sub(_ a: BigU, _ b: BigU) -> BigU {
        var r = BigU(one: false)
        r.w = [UInt32](repeating: 0, count: a.w.count)
        var borrow: UInt64 = 0
        for i in 0..<a.w.count {
            let subtrahend = (i < b.w.count ? UInt64(b.w[i]) : 0) + borrow
            let ai = UInt64(a.w[i])
            if ai >= subtrahend {
                r.w[i] = UInt32(ai - subtrahend)
                borrow = 0
            } else {
                r.w[i] = UInt32((UInt64(1) << 32) + ai - subtrahend)
                borrow = 1
            }
        }
        r.trim()
        return r
    }
    static func mul(_ a: BigU, _ b: BigU) -> BigU {
        var r = BigU(one: false)
        r.w = [UInt32](repeating: 0, count: a.w.count + b.w.count)
        for i in 0..<a.w.count {
            var carry: UInt64 = 0
            for j in 0..<b.w.count {
                let cur = UInt64(r.w[i + j]) + UInt64(a.w[i]) * UInt64(b.w[j]) + carry
                r.w[i + j] = UInt32(truncatingIfNeeded: cur)
                carry = cur >> 32
            }
            var k = i + b.w.count
            while carry > 0 && k < r.w.count {
                let cur = UInt64(r.w[k]) + carry
                r.w[k] = UInt32(truncatingIfNeeded: cur)
                carry = cur >> 32
                k += 1
            }
        }
        r.trim()
        return r
    }
    static func mod(_ x: BigU, _ m: BigU) -> BigU {
        if cmp(x, m) < 0 { return x }
        var r = BigU(one: false)
        let bytes = x.bigEndianBytes()
        let totalBits = bytes.count * 8
        var i = totalBits - 1
        while i >= 0 {
            // r <<= 1
            var carry: UInt32 = 0
            for k in 0..<r.w.count {
                let nc = r.w[k] >> 31
                r.w[k] = (r.w[k] << 1) | carry
                carry = nc
            }
            if carry > 0 { r.w.append(carry) }
            let byte = bytes[bytes.count - 1 - i / 8]
            if (byte >> (i % 8)) & 1 == 1 { r.w[0] |= 1 }
            if cmp(r, m) >= 0 { r = sub(r, m) }
            i -= 1
        }
        r.trim()
        return r
    }
}
