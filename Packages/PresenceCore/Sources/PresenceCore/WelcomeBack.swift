import Foundation

/// 記住這次離開了多久。解鎖時人已經回來了，當下的狀態看不出來。
public struct Absence: Sendable, Equatable {
    /// 路過一下又走掉，仍算同一次離開。
    private static let blip: TimeInterval = 60
    /// 回來這麼久才解鎖，就不是「剛回來」了。
    private static let freshness: TimeInterval = 300

    private var since: Date?
    private var returnedAt: Date?

    public init() {}

    /// 每次狀態更新時呼叫。訊號未知或正在變弱時不動：還不確定人在不在。
    public mutating func observe(_ presence: Presence, at now: Date) {
        switch presence {
        case .away(_, let start):
            if since == nil || returnedAt.map({ now.timeIntervalSince($0) >= Self.blip }) == true { since = start }
            returnedAt = nil
        case .near:
            if since != nil, returnedAt == nil { returnedAt = now }
        case .unknown, .leaving:
            break
        }
    }

    /// 剛結束的這次離開多久；沒有離開過、或早就回來了，是 nil。
    public func duration(at now: Date) -> TimeInterval? {
        guard let since else { return nil }
        guard let returnedAt else { return now.timeIntervalSince(since) }
        guard now.timeIntervalSince(returnedAt) <= Self.freshness else { return nil }
        return returnedAt.timeIntervalSince(since)
    }

    /// 解鎖之後呼叫，下一次離開重新算。
    public mutating func clear() {
        self = Absence()
    }
}

/// 回來解鎖後，桌面上方那一小句要不要出現、寫什麼。平常是「離開 23 分鐘」，有事才換成別句，一次一件。
public enum WelcomeBack: Sendable, Equatable {
    /// 離開了幾秒。
    case away(TimeInterval)
    case someoneUnlocked
    /// 剩幾 %，沒接電源。
    case lowBattery(Int)
    case phoneNotConnected

    /// 離開不到這麼久就不說：去倒杯水回來不需要歡迎。
    public static let minimumAbsence: TimeInterval = 5 * 60
    private static let lowBatteryLevel = 20

    public struct Context: Sendable {
        /// `Absence.duration`；沒有真的離開過（自己鎖了又坐著）是 nil。
        public var absence: TimeInterval?
        /// 由 Presence 打字，或等候期間由手錶、Touch ID 解開。
        public var unlockedOnReturn = false
        /// 確定已經解鎖；查不到就當沒有，不能畫在鎖定畫面上。
        public var isUnlocked = false
        /// 正在播簡報、鏡像輸出或使用麥克風：別人看得到畫面，不要出現。
        public var isSharingScreen = false
        public var someoneUnlockedWhileAway = false
        public var battery: Int?
        public var onACPower: Bool?
        /// 有配對 iPhone、但現在沒連上。
        public var phoneMissing = false

        public init() {}
    }

    /// nil 就是不顯示。
    public static func decide(_ context: Context) -> WelcomeBack? {
        guard let absence = context.absence, absence >= minimumAbsence,
              context.unlockedOnReturn, context.isUnlocked, !context.isSharingScreen else { return nil }
        if context.someoneUnlockedWhileAway { return .someoneUnlocked }
        if let battery = context.battery, battery <= lowBatteryLevel, context.onACPower == false { return .lowBattery(battery) }
        if context.phoneMissing { return .phoneNotConnected }
        return .away(absence)
    }
}
