import Foundation

/// 判定人回來之後，什麼時候可以開始打密碼。
///
/// 開了「用 Apple Watch 解鎖」的話，螢幕一亮 macOS 就會自己試著解鎖（2 到 3 秒，失敗約 4.4 秒），
/// 這段時間密碼欄是藏起來的，太早打字會落空，還算一次失敗。所以要先等它。
/// 但這段停留同時也在擋路過的人：直接縮短，路過一次就解開的機率會變成好幾倍。
/// 所以不管知道多少，都不會低於 `minimumWait`。
///
/// 系統的兩個值（有沒有開、是不是正在進行）讀不到時是 nil，那就完全照不知道的情況處理。
public struct WatchUnlockWait: Sendable, Equatable {
    public enum Decision: Sendable, Equatable {
        case keepWaiting
        case mayType
    }

    public static let minimumWait: TimeInterval = 1.5
    /// 不確定手錶會不會解鎖時等這麼久。
    public static let fullWait: TimeInterval = 5
    /// 系統一直說「正在用手錶解鎖」時，最多等到這裡。
    public static let inProgressLimit: TimeInterval = 6
    /// 手錶成功的那一刻，「進行中」也會變成沒有；多等一下看是不是真的解開了，免得撞在一起。
    public static let settleAfterWatch: TimeInterval = 0.4
    /// 開始等的這麼久以內被使用者叫醒的，才從螢幕亮起算。更早就亮著的，跟現在走過來的人無關。
    public static let recentWake: TimeInterval = 10
    /// 連續這麼多次都是 Presence 打字才解開，就當作這台 Mac 沒用手錶解鎖。
    public static let typedStreakToShorten = 3

    private let watchUnlockEnabled: Bool?
    private let typedStreak: Int
    private let countsFromDisplayWake: Bool
    private var sawInProgress = false
    private var endedAt: TimeInterval?

    /// - Parameters:
    ///   - watchUnlockEnabled: 系統有沒有開手錶解鎖；讀不到是 nil。
    ///   - typedStreak: 連續由 Presence 打字解開的次數。
    ///   - displayWokenByUser: 螢幕是使用者按鍵盤滑鼠叫醒的，不是 Presence。
    ///   - isRetry: 同一個意圖的第二次以後。重試要照樣等滿，那段停留是在確認人真的留在這裡。
    public init(watchUnlockEnabled: Bool?, typedStreak: Int, displayWokenByUser: Bool, isRetry: Bool) {
        self.watchUnlockEnabled = watchUnlockEnabled
        self.typedStreak = typedStreak
        // 使用者自己叫醒螢幕時，系統當下就開始找手錶了，從亮起算就好，不必從判定回來重等一次
        countsFromDisplayWake = watchUnlockEnabled != nil && displayWokenByUser && !isRetry
    }

    /// 等待期間每 0.1 秒左右問一次（螢幕已經解開就不用問了）。
    /// - Parameters:
    ///   - elapsed: 從開始等（判定回來）起過了幾秒。
    ///   - displayAwakeFor: 螢幕已經亮了幾秒；不知道是 nil。
    ///   - inProgress: 系統是不是正在用手錶解鎖；讀不到是 nil。
    public mutating func decide(elapsed: TimeInterval, displayAwakeFor: TimeInterval?, inProgress: Bool?) -> Decision {
        if inProgress == true {
            sawInProgress = true
            endedAt = nil
        } else if inProgress == false, sawInProgress, endedAt == nil {
            endedAt = elapsed
        }

        guard elapsed >= Self.minimumWait else { return .keepWaiting }
        if inProgress == true { return elapsed >= Self.inProgressLimit ? .mayType : .keepWaiting }
        // 手錶試過、沒成功：不用等滿 5 秒
        if let endedAt { return elapsed - endedAt >= Self.settleAfterWatch ? .mayType : .keepWaiting }

        let knownUnused = watchUnlockEnabled == false || typedStreak >= Self.typedStreakToShorten
        let wait = knownUnused ? Self.minimumWait : Self.fullWait
        if elapsed >= wait { return .mayType }
        if countsFromDisplayWake, let displayAwakeFor, displayAwakeFor >= wait,
           displayAwakeFor - elapsed <= Self.recentWake { return .mayType }
        return .keepWaiting
    }

    /// 等待期間被系統解開了，「連續由 Presence 打字解開」的次數要不要歸零（歸零後會恢復等 5 秒）。
    /// 手錶最快也要 2 秒左右；螢幕原本關著、1.8 秒內就解開的多半是自己按了 Touch ID，跟手錶無關。
    public static func resetsTypedStreak(displayWasAsleep: Bool, unlockedAfter: TimeInterval,
                                         watchUnlockEnabled: Bool? = nil) -> Bool {
        if watchUnlockEnabled == false { return false }
        return !(displayWasAsleep && unlockedAfter <= 1.8)
    }

    /// 打第一段字之前，還要等螢幕亮多久。密碼欄在亮起後 0.2 到 0.3 秒才準備好，留到 0.5 秒；
    /// 從亮起那一刻算，前面已經等過就不重複等。不知道什麼時候亮的就等滿。
    public static func settleDelay(displayAwakeFor: TimeInterval?) -> TimeInterval {
        guard let displayAwakeFor else { return 0.5 }
        return min(max(0.5 - displayAwakeFor, 0), 0.5)
    }
}
