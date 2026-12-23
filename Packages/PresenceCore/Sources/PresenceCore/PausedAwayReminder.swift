import Foundation

/// 手動暫停之後人走開了：Mac 不會鎖，最長可以開著好幾個小時，所以提醒手機一次。
/// 只管手動暫停；信任的網路、簡報、時段是使用者事先設好的，不提醒。
public struct PausedAwayReminder: Sendable, Equatable {
    /// Mac 閒置滿這麼久才提醒：旁邊有人在用，或你只是走遠一點，都不算。
    private static let idleBeforeReminding: TimeInterval = 60

    /// 正在提醒。人回來、鎖上或暫停結束就收掉。
    public private(set) var isActive = false
    /// 已經提醒過的那次暫停，用到期時間辨認；同一次不提醒第二次。
    private var remindedPause: Date?

    public init() {}

    /// 每次狀態更新時呼叫；回傳現在要不要提醒（跟 `isActive` 一樣）。
    /// - Parameter manualPauseUntil: 手動暫停到什麼時候；沒有暫停，或是簡報、遠端操作設的暫停，傳 nil。
    @discardableResult
    public mutating func update(manualPauseUntil: Date?, presence: Presence, idle: TimeInterval,
                                screenLocked: Bool, at now: Date) -> Bool {
        guard let until = manualPauseUntil, now < until, !screenLocked, presence != .near else {
            isActive = false
            return false
        }
        if !isActive, remindedPause != until, case .away = presence, idle >= Self.idleBeforeReminding {
            isActive = true
            remindedPause = until
        }
        return isActive
    }
}
