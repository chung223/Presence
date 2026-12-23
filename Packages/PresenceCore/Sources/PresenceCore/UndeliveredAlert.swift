import Foundation

/// 你不在時有人解鎖了 Mac，而你的手機那時不在範圍內：記著，等手機連回來再補說一次。
///
/// 手錶沿用 iPhone 的配對，而且常常比手機先連上。手錶不會跳這種通知，讓它收走的話手機就永遠不知道了，
/// 所以手錶連上時不送、也不清掉。
public struct UndeliveredAlert: Sendable, Equatable {
    public enum Disposition: Sendable, Equatable {
        /// 跟著這次的回覆送出去，送到了再清掉。
        case deliver
        /// 不用說了，清掉。
        case drop
        /// 還不是時候，留著。
        case hold
    }

    /// 太久以前的事，現在說只會讓人困惑。
    private static let lifetime: TimeInterval = 24 * 3600
    /// 解鎖後這麼快手機就連上，多半是你自己先坐下、手機晚一點才連到。
    private static let probablyYou: TimeInterval = 120

    /// 最近一次發生的時間。
    public private(set) var at: Date
    /// 一共幾次。
    public private(set) var count = 1

    public init(at now: Date) {
        at = now
    }

    /// 又發生一次：只留最新的時間。
    public mutating func add(at now: Date) {
        if now.timeIntervalSince(at) > Self.lifetime { count = 0 }
        at = now
        count += 1
    }

    /// 有裝置連上並打過招呼時問。
    public func disposition(isWatch: Bool, at now: Date) -> Disposition {
        let age = now.timeIntervalSince(at)
        if age > Self.lifetime { return .drop }
        if isWatch { return .hold }
        return age < Self.probablyYou ? .drop : .deliver
    }
}
