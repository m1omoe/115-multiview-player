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
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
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
}
