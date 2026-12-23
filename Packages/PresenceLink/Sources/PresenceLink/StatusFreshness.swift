import Foundation

/// 手上的狀態能不能當成「現在的樣子」。斷線後狀態卡還是綠色的「在附近」，人會以為是真的。
///
/// 只有 `.live` 用狀態的顏色；`.lastKnown` 用灰色、寫上時間（`LinkStatus.lastKnownText`）；`.none` 是從來沒收到過。
public enum StatusFreshness: Sendable, Equatable {
    case live
    /// 上次確定的時間。
    case lastKnown(Date)
    case none

    /// 藍牙偶爾斷一兩秒就自己連回來（實測 1.6～2.1 秒），這段時間不要變灰又變回來。
    public static let grace: TimeInterval = 3

    /// - Parameters:
    ///   - shown: 畫面上的狀態（`SharedStatus.toShow`）。上次存的不等 3 秒：打開 App 第一格就要說這是上次的。
    ///   - lostAt: `LinkCentral.lostAt`，這次斷線的時間。
    public static func evaluate(_ shown: SharedStatus.Shown, state: LinkCentral.State, lostAt: Date?, now: Date) -> StatusFreshness {
        guard state != .notPaired, shown.status != nil, let updatedAt = shown.updatedAt else { return .none }
        if shown.isSaved { return .lastKnown(updatedAt) }
        switch state {
        case .connected:
            return .live
        case .notPaired, .bluetoothOff, .unauthorized:
            // 藍牙關著不會自己連回來，沒有必要等
            return .lastKnown(updatedAt)
        case .idle, .searching, .connecting:
            return graceEnds(lostAt: lostAt, now: now) == nil ? .lastKnown(updatedAt) : .live
        }
    }

    /// 斷線後什麼時候要再算一次（沒有人會來通知時間到了）；不用等是 nil。
    public static func graceEnds(lostAt: Date?, now: Date) -> Date? {
        guard let lostAt else { return nil }
        let elapsed = now.timeIntervalSince(lostAt)
        return (0..<grace).contains(elapsed) ? lostAt.addingTimeInterval(grace) : nil
    }
}
