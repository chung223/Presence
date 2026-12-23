import AppKit
import PresenceCore
import PresenceLink

/// 示範模式（開發版加 `-PresenceDemo YES` 啟動）：假裝置、模擬訊號，給截圖與宣傳影片用。
///
/// 不接手正在執行的 Presence，不讀寫真正的設定、事件紀錄、在座時間、密碼與登入項目，
/// 也不真的鎖定或解鎖螢幕（鎖定狀態只存在 `ScreenSession.demoLocked`）。
/// 加 `-PresenceDemoScript YES` 會照腳本離開再回來（見 `targetRSSI`）。
/// 加 `-PresenceDemoCase <名稱>` 停在某一種狀態，名稱見 `DemoCase`。
/// 加 `-PresenceDemoSnapshot <資料夾>` 不開視窗，把每一頁畫成圖片後結束（見 `DemoSnapshot`）。
nonisolated enum Demo {
    enum DemoCase: String {
        case near, leaving, confirming, away, paused, setup
        /// 送出鎖定但沒鎖上。
        case lockFailed
        /// 「剛才你還在座位上嗎？」
        case correction
        /// 「剛才沒自動解鎖：…」
        case missed
        /// 剛回來時桌面上方那一小句。
        case welcome
    }

    #if DEBUG
    static let isActive = UserDefaults.standard.bool(forKey: "PresenceDemo")
    static let demoCase = isActive ? DemoCase(rawValue: UserDefaults.standard.string(forKey: "PresenceDemoCase") ?? "") : nil
    static let snapshotFolder: URL? = isActive
        ? UserDefaults.standard.string(forKey: "PresenceDemoSnapshot").map { URL(fileURLWithPath: $0, isDirectory: true) } : nil
    #else
    static let isActive = false
    static let demoCase: DemoCase? = nil
    static let snapshotFolder: URL? = nil
    #endif

    static var isSnapshotting: Bool { snapshotFolder != nil }
}

#if DEBUG
@MainActor
extension Demo {
    static let runsScript = UserDefaults.standard.bool(forKey: "PresenceDemoScript")

    /// `-PresenceDemoWindowSize 1000x720`：視窗或圖片的大小（點）。
    static let windowSize: NSSize? = {
        let parts = UserDefaults.standard.string(forKey: "PresenceDemoWindowSize")?.split(separator: "x").compactMap { Double($0) } ?? []
        return parts.count == 2 ? NSSize(width: parts[0], height: parts[1]) : nil
    }()

    static let iPhoneID = UUID(uuidString: "42857EBD-9CF8-4C86-BDA2-2A8D18C603C7")!
    static let watchID = UUID(uuidString: "CCF09853-188B-46B0-80A2-E2E5625A7B91")!
    static let pairingID = UUID(uuidString: "F7E5176C-86AF-4201-956E-A7C19F28CCC9")!
    static let macName = "MacBook Pro"

    /// 示範用的設定存在另一個網域，每次啟動清空，不會動到真正的設定。
    static let defaults: UserDefaults = {
        let name = "com.chung.presence.demo"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    private static var isChinese: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") == true }

    static var preferences: Preferences {
        var prefs = Preferences()
        prefs.devices = demoCase == .setup ? [] : [
            MonitoredDevice(id: iPhoneID, name: "iPhone", unlockRSSI: -62, lockRSSI: -76),
            MonitoredDevice(id: watchID, name: "Apple Watch", unlockRSSI: -66, lockRSSI: -80),
        ]
        prefs.lockDelay = 5
        prefs.lockHotKey = try? JSONDecoder().decode(HotKey.self, from: Data(#"{"keyCode":37,"modifiers":4352,"display":"⌃⌘L"}"#.utf8))
        prefs.context.trustedNetworks = [.init(id: "a4:83:e7:2b:41:0c", name: isChinese ? "家裡" : "Home")]
        return prefs
    }

    static let nearby: [BluetoothMonitor.NearbyDevice] = [
        // 第一次設定時手機貼在 Mac 旁邊，比誰都強
        .init(id: iPhoneID, name: "iPhone", rssi: demoCase == .setup ? -36 : -52, lastSeen: Date()),
        .init(id: watchID, name: "Apple Watch", rssi: -58, lastSeen: Date()),
        .init(id: UUID(uuidString: "72216564-2DF0-4B06-B5BF-A8F19001B529")!, name: "Magic Keyboard", rssi: -49, lastSeen: Date()),
        .init(id: UUID(uuidString: "85B4E7F7-84E7-4914-8875-9E7A71A49C30")!, name: "AirPods Pro", rssi: -67, lastSeen: Date()),
        .init(id: UUID(uuidString: "C4CA8BA1-986C-4CB5-A729-56D7E66D9A2E")!, name: "iPad", rssi: -74, lastSeen: Date()),
    ]

    static var pairedDevices: [PairedDevice] {
        [PairedDevice(id: pairingID, name: "iPhone", createdAt: Date().addingTimeInterval(-6 * 86400), lastSeen: Date())]
    }

    /// 平常的訊號強度；腳本模式下照時間離開再回來。nil 表示這一刻收不到。
    static func targetRSSI(for id: UUID, elapsed t: TimeInterval) -> Int? {
        let near = id == iPhoneID ? -52 : -58
        let far = id == iPhoneID ? -90 : -94
        switch demoCase {
        case .leaving, .confirming: return near - 30
        case .away, .lockFailed: return far
        default: break
        }
        guard runsScript else { return near }
        func ramp(_ from: Int, _ to: Int, _ start: TimeInterval, _ length: TimeInterval) -> Int {
            from + Int((Double(to - from) * min(1, max(0, (t - start) / length))).rounded())
        }
        switch t {
        case ..<10: return near
        case ..<16: return ramp(near, far, 10, 6)
        case ..<34: return Bool.random() ? far : nil
        case ..<38: return ramp(far, near, 34, 4)
        default: return near
        }
    }

    /// 啟動之前那三分鐘的訊號：離開中、已離開的情境要看得到是怎麼走開的。
    static func pastRSSI(for id: UUID, secondsAgo: TimeInterval) -> Int {
        let near = id == iPhoneID ? -52 : -58
        let now = targetRSSI(for: id, elapsed: 0) ?? near
        let leftAt: TimeInterval = demoCase == .away || demoCase == .lockFailed ? 50 : 4
        return near + Int((Double(now - near) * min(1, max(0, (leftAt + 10 - secondsAgo) / 10))).rounded())
    }

    /// 過去一週的在座時間，今天這一段從 48 分鐘前開始。
    static func deskTime(now: Date) -> DeskTime {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        var sessions: [[String: Double]] = []
        func add(_ day: Date, _ start: Double, _ end: Double) {
            sessions.append(["start": day.addingTimeInterval(start * 3600).timeIntervalSinceReferenceDate,
                             "end": day.addingTimeInterval(end * 3600).timeIntervalSinceReferenceDate])
        }
        let pattern: [[(Double, Double)]] = [
            [(9.2, 10.9), (11.1, 12.3), (13.4, 15.6), (15.8, 17.9)],
            [(9.5, 11.8), (13.2, 14.4), (14.6, 18.1)],
            [(10.0, 12.1), (13.5, 16.2)],
            [(9.0, 10.2), (10.4, 12.4), (13.1, 17.3)],
            [(9.4, 11.6), (13.0, 15.1), (15.3, 16.8)],
            [(10.3, 12.0), (14.0, 15.4)],
        ]
        for (offset, ranges) in pattern.enumerated() {
            guard let day = calendar.date(byAdding: .day, value: -(offset + 1), to: today) else { continue }
            ranges.forEach { add(day, $0.0, $0.1) }
        }
        let current = now.addingTimeInterval(-48 * 60)
        for (start, end) in [(-5.6, -4.1), (-3.9, -2.2)] {
            let s = now.addingTimeInterval(start * 3600), e = now.addingTimeInterval(end * 3600)
            if s >= today { sessions.append(["start": s.timeIntervalSinceReferenceDate, "end": e.timeIntervalSinceReferenceDate]) }
        }
        let json: [String: Any] = [
            "sessions": sessions,
            "currentStart": max(current, today).timeIntervalSinceReferenceDate,
            "lastSeenNear": now.timeIntervalSinceReferenceDate,
            "remindersInSession": 0,
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return (try? JSONDecoder().decode(DeskTime.self, from: data)) ?? DeskTime()
    }

    /// 事件紀錄：今天和昨天幾次離開、回來、從 iPhone 鎖定。訊息和 AppModel 用同一組字串，才有翻譯。
    static func logEntries(now: Date) -> [EventLog.Entry] {
        let left = String(localized: "你離開了，已自動鎖定")
        let returned = String(localized: "你回來了，已自動解鎖")
        func at(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }
        func unlocked(_ minutesAgo: Double) -> EventLog.Entry {
            let end = at(minutesAgo)
            var trace = UnlockTrace(source: .arrived, at: end.addingTimeInterval(-3.1))
            trace.mark(.displayOn, at: end.addingTimeInterval(-2.8))
            trace.mark(.phoneAnswered, at: end.addingTimeInterval(-2.3))
            trace.mark(.typingStarted, at: end.addingTimeInterval(-1.6))
            trace.mark(.unlocked, at: end)
            trace.phoneRSSI = -55
            trace.outcome = .unlocked
            return .init(date: end, kind: .unlocked, message: returned, trace: trace)
        }
        return [
            .init(date: at(1530), kind: .locked, message: left),
            unlocked(1512),
            .init(date: at(1395), kind: .locked, message: String(localized: "收不到手機的訊號，已自動鎖定")),
            .init(date: at(338), kind: .info, message: String(localized: "Presence 已啟動")),
            .init(date: at(246), kind: .locked, message: left),
            unlocked(234),
            .init(date: at(132), kind: .locked, message: left),
            unlocked(77),
            .init(date: at(52), kind: .locked, message: String(localized: "從 iPhone 或手錶鎖定")),
            .init(date: at(48), kind: .unlocked, message: String(localized: "你回來了，已由 Apple Watch 或 Touch ID 解鎖")),
        ]
    }
}

extension Demo.DemoCase {
    /// 直接指定的狀態；nil 表示照模擬訊號算。
    @MainActor
    var status: AppModel.Status? {
        switch self {
        case .near, .correction, .missed, .welcome: .near
        case .leaving: .leaving(remaining: 3)
        case .confirming: .leaving(remaining: 0)
        case .away, .lockFailed: .away(.weakSignal)
        case .paused, .setup: nil
        }
    }
}
#endif
