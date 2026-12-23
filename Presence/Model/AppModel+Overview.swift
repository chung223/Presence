import Foundation
import PresenceCore

/// 總覽的狀態卡用的。大字只寫一件事，後半句放到小字：整句放在大字會折行，按鈕也會被擠走。
/// 選單列一行就放得下，直接用 `headline`。
extension AppModel {
    var cardTitle: String {
        switch status {
        case .suspended(let reason, _): Status.describe(reason)
        case .lockPending(userActive: true): String(localized: "先不鎖定")
        case .lockPending(userActive: false):
            secondsUntilLock.map { String(localized: "\(Int($0.rounded(.up))) 秒後鎖定") } ?? headline
        default: headline
        }
    }

    var cardDetail: String? {
        switch status {
        case .suspended(_, let unlockToo): unlockToo ? String(localized: "暫停自動鎖定與解鎖") : String(localized: "暫停自動鎖定")
        case .lockPending(userActive: true): String(localized: "你還在操作")
        case .lockPending(userActive: false): secondsUntilLock == nil ? nil : String(localized: "動一下就取消")
        default: subheadline
        }
    }

    /// 人走遠了現在真的會不會鎖。暫停、情境符合時尺上不要寫「鎖定」。
    var locksNow: Bool { preferences.lockEnabled && !isPaused && suspension == nil }

    /// 人回來了現在真的會不會解。
    var unlocksNow: Bool {
        preferences.unlockEnabled && !isPaused && !(suspension != nil && preferences.context.alsoSuspendUnlock)
    }
}
