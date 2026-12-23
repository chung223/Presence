import Foundation

/// 「剛才你還在座位上嗎？」：自動鎖定後馬上被手動解開，多半是鎖錯了，問一句，由本人確認才調整。
///
/// 也可能是離開又馬上回來，所以只是建議，而且幅度有限、一天最多問一次、可以復原。
/// 只會讓它晚一點鎖，絕不動解鎖門檻：門檻調錯頂多晚鎖，不會讓別人解開。
public struct LockCorrection: Sendable, Equatable {
    public struct Change<Value: Sendable & Equatable>: Sendable, Equatable {
        /// 原本的值，按「復原」時寫回去。
        public let before: Value
        public let after: Value
    }

    public enum Suggestion: Sendable, Equatable {
        /// 「調遠一點」：每台新的鎖定門檻，只列有變的。
        case lockThresholds([UUID: Change<Int>])
        /// 「多等一下」：收不到訊號多久才鎖。
        case signalTimeout(Change<TimeInterval>)
    }

    /// 鎖定後這麼久內被手動解開才問。
    private static let window: TimeInterval = 20
    private static let step = 4
    /// 再低就幾乎收不到了，門檻等於沒有作用。
    public static let lowestLockRSSI = -92
    /// 設定頁「完全收不到訊號多久就鎖定」的選項。
    public static let signalTimeoutSteps: [TimeInterval] = [30, 60, 120, 300, 600]

    private struct AutoLock: Sendable, Equatable {
        let at: Date
        let reason: DepartureReason
        let readings: [UUID: Int]
    }

    private var lastLock: AutoLock?
    private var lastSuggestedAt: Date?

    public init() {}

    /// 自動鎖定時呼叫。`readings`：當時 `PresenceGroup.weakReadings`。
    public mutating func didLock(reason: DepartureReason, readings: [UUID: Int], at now: Date) {
        lastLock = AutoLock(at: now, reason: reason, readings: readings)
    }

    /// 使用者自己鎖的：接下來解開跟鎖錯無關。
    public mutating func didLockManually() {
        lastLock = nil
    }

    /// 螢幕解開時呼叫；回傳要問的建議，不用問就是 nil。
    /// - Parameters:
    ///   - manually: 使用者自己解的（不是 Presence 打字，也不是等候期間由手錶解開）。
    ///   - lockThresholds: 每台目前的鎖定門檻。
    public mutating func didUnlock(manually: Bool, lockThresholds: [UUID: Int], signalTimeout: TimeInterval,
                                   at now: Date, calendar: Calendar = .current) -> Suggestion? {
        defer { lastLock = nil }
        guard manually, let lock = lastLock, now.timeIntervalSince(lock.at) <= Self.window else { return nil }
        if let last = lastSuggestedAt, calendar.isDate(last, inSameDayAs: now) { return nil }

        let suggestion: Suggestion
        switch lock.reason {
        case .weakSignal:
            var changes: [UUID: Change<Int>] = [:]
            for (id, current) in lockThresholds {
                guard let reading = lock.readings[id] else { continue }
                let lowered = max(min(current, reading) - Self.step, Self.lowestLockRSSI)
                // 已經比下限還低的不能反而調高
                if lowered < current { changes[id] = Change(before: current, after: lowered) }
            }
            guard !changes.isEmpty else { return nil }
            suggestion = .lockThresholds(changes)
        case .signalLost:
            guard let next = Self.signalTimeoutSteps.first(where: { $0 > signalTimeout }) else { return nil }
            suggestion = .signalTimeout(Change(before: signalTimeout, after: next))
        }
        lastSuggestedAt = now
        return suggestion
    }
}
