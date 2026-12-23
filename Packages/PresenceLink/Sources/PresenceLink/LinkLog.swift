import Foundation
import os

/// 連線過程的簡單紀錄，寫在 App 的 Documents/link-log.txt，
/// 開發時可以用 `xcrun devicectl device copy from` 取回。不記錄金鑰或指令內容以外的資料。
public enum LinkLog {
    private static let logger = Logger(subsystem: "com.chung.presence.link", category: "link")
    private static let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        .map { LinkLogFile(url: $0.appendingPathComponent("link-log.txt")) }

    /// 馬上返回：寫檔在背景做，不佔用送指令的主執行緒。
    public static func write(_ message: String) {
        logger.info("\(message, privacy: .public)")
        file?.write(message)
    }

    /// 等還沒寫完的寫完。App 進背景、快被系統暫停前呼叫，不然最後幾行要等下次醒來才寫。
    public static func flush() {
        file?.flush()
    }
}

/// 照順序在背景寫入的紀錄檔。
final class LinkLogFile: Sendable {
    private static let maxBytes = 200_000

    private let url: URL
    private let queue = DispatchQueue(label: "com.chung.presence.link-log", qos: .utility)
    /// 每次重建很慢；只在 `queue` 上用。
    private let formatter: DateFormatter

    init(url: URL) {
        self.url = url
        formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
    }

    /// 時間在呼叫當下就取：排隊寫入時可能已經晚了。
    func write(_ message: String, at date: Date = Date()) {
        queue.async { [self] in append(message, at: date) }
    }

    func flush() {
        queue.sync {}
    }

    private func append(_ message: String, at date: Date) {
        let line = Data("\(formatter.string(from: date)) \(message)\n".utf8)
        // 太大就從頭開始，避免無限長大
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), size > Self.maxBytes {
            try? FileManager.default.removeItem(at: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }
}
