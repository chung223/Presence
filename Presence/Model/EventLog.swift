import Foundation
import Observation
import os
import PresenceCore

/// 鎖定、解鎖等事件的紀錄。存在 Application Support/Presence/events.json，最多保留 500 筆。
/// 不記錄 RSSI 的每一筆樣本，也絕不記錄密碼或其長度。
@Observable
final class EventLog {
    enum Kind: String, Codable {
        case locked, unlocked, manualUnlock, intruded, unlockFailed, warning, info

        var symbol: String {
            switch self {
            case .locked: "lock.fill"
            case .unlocked: "lock.open.fill"
            case .manualUnlock: "hand.raised.fill"
            case .intruded: "person.fill.questionmark"
            case .unlockFailed: "xmark.octagon.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .info: "info.circle"
            }
        }
    }

    struct Entry: Codable, Identifiable, Equatable {
        var id = UUID()
        let date: Date
        let kind: Kind
        let message: String
        /// 附加的檔案（例如拍照存證的照片）路徑。
        var attachment: String?
        /// 自動解鎖每一關花了多久（見 UnlockTrace），給想知道「今天怎麼特別慢」的人看。
        var trace: UnlockTrace?
    }

    private(set) var entries: [Entry] = []

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let logger = Logger(subsystem: "com.chung.presence", category: "events")
    private static let limit = 500

    init(directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Presence", isDirectory: true)) {
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fileURL = directory.appendingPathComponent("events.json")
        } else {
            fileURL = nil
        }
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            // 0.5 以前把除錯用的英文也寫進紀錄，使用者看不懂，不再顯示
            entries = saved.filter { !$0.message.hasPrefix("unlock diagnostic") }
        }
    }

    func add(_ kind: Kind, _ message: String, attachment: URL? = nil, trace: UnlockTrace? = nil) {
        logger.info("[\(kind.rawValue, privacy: .public)] \(message, privacy: .public)")
        entries.append(Entry(date: Date(), kind: kind, message: message, attachment: attachment?.path, trace: trace))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        save()
    }

    /// 依日期分段，新的在前面。
    func days(calendar: Calendar = .current) -> [DaySection<Entry>] {
        DaySection.split(entries, calendar: calendar) { $0.date }
    }

    #if DEBUG
    /// 示範模式：換成假的紀錄（不存檔，見 `Demo`）。
    func seedDemo(_ demo: [Entry]) {
        entries = demo
    }
    #endif

    func clear() {
        entries.removeAll()
        save()
    }

    var fileLocation: URL? { fileURL }

    private func save() {
        guard let fileURL, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

extension DaySection where Item == EventLog.Entry {
    /// 「今天」「昨天」「12月21日」，依系統語言。
    func title(now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return String(localized: "今天") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(day, inSameDayAs: yesterday) {
            return String(localized: "昨天")
        }
        return day.formatted(.dateTime.month().day())
    }

    /// 這天鎖定了幾次。
    var lockCount: Int { items.count { $0.kind == .locked } }
}
