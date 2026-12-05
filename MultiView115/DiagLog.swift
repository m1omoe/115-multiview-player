import Foundation

/// 诊断日志：追加写 Documents/mv115-diag.log，行首带毫秒时间戳，串行队列保证线程安全。
/// 启动时文件超过 2MB 先截断重开；运行中写满 2MB 同样截断（留标记行）。
/// 只记事件与关键参数值，不记 Cookie、不记带 token 的 URL。
final class DiagLog {
    static let shared = DiagLog()
    static let fileURL: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("mv115-diag.log")

    private let queue = DispatchQueue(label: "com.mv115.diaglog")
    private let maxBytes: UInt64 = 2 * 1024 * 1024
    private var handle: FileHandle?
    private var bytesWritten: UInt64 = 0
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        queue.sync { openLocked() }
    }

    static func log(_ message: String) { shared.append(message) }

    func append(_ message: String) {
        queue.async { [weak self] in self?.writeLocked(message) }
    }

    /// 导出前调用：等队列里的行全部落盘
    func flush() { queue.sync {} }

    /// 清除日志：截断文件并写一条标记（设置页按钮调用）
    func clear() {
        queue.async { [weak self] in
            guard let self else { return }
            self.truncateLocked()
            self.writeLocked("日志已清除")
        }
    }

    // MARK: 以下方法只在 queue 上执行

    private func openLocked() {
        let url = DiagLog.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        handle = h
        let size = h.seekToEndOfFile()
        if size > maxBytes {
            truncateLocked() // 启动时超限：截断重开
        } else {
            bytesWritten = size
        }
    }

    private func truncateLocked() {
        guard let h = handle else { return }
        h.truncateFile(atOffset: 0)
        h.seek(toFileOffset: 0)
        bytesWritten = 0
    }

    private func writeLocked(_ message: String) {
        if handle == nil { openLocked() }
        guard let h = handle else { return }
        if bytesWritten > maxBytes {
            truncateLocked()
            writeLineLocked("日志超 2MB 已截断重开", to: h)
        }
        writeLineLocked(message, to: h)
    }

    private func writeLineLocked(_ message: String, to h: FileHandle) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        h.write(data)
        bytesWritten += UInt64(data.count)
    }
}
