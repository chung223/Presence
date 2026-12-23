import Foundation

/// 決定什麼時候真的要鎖定或嘗試解鎖：手動鎖定、暫停、解鎖失敗次數都在這裡處理。
public struct Automation: Sendable, Equatable {
    /// 連續失敗幾次後停止自動解鎖，直到重新設定密碼或手動恢復（避免密碼錯誤一直累積）。
    public static let maximumFailures = 2
    /// 兩次解鎖嘗試之間至少間隔幾秒。
    public static let attemptCooldown: TimeInterval = 10
    /// 失敗停用後，同一天最多自動恢復幾次。密碼沒錯卻一直失敗時（例如密碼欄老是還沒出現），
    /// 一直恢復等於每次鎖定都再錯兩次。
    public static let maximumRecoveriesPerDay = 2

    /// 使用者按了「立即鎖定」：要等離開夠久再回來才自動解鎖。
    public private(set) var manualHold = false
    /// 連續失敗次數。只有自動解鎖成功或使用者重設才歸零；手動解鎖不算，
    /// 否則密碼過期時每次鎖定都會再錯兩次。
    public private(set) var failures = 0
    public private(set) var pausedUntil: Date?
    private var manualLockAt: Date?
    private var lastAttemptAt: Date?
    /// 這次停用已經驗證過密碼了。
    private var hasRecheckedPassword = false
    private var recoveryDay: Date?
    private var recoveriesToday = 0

    public init() {}

    public func isPaused(at now: Date) -> Bool {
        guard let until = pausedUntil else { return false }
        return now < until
    }

    public var isBlockedByFailures: Bool { failures >= Self.maximumFailures }

    public mutating func pause(until date: Date?) {
        pausedUntil = date
    }

    public mutating func didLockManually(at now: Date) {
        manualHold = true
        manualLockAt = now
    }

    /// 每次狀態更新時呼叫：從手動鎖定之後算起，離開超過 `rearm` 秒，就解除保留。
    public mutating func observe(_ presence: Presence, rearm: TimeInterval, at now: Date) {
        guard manualHold, case .away(_, let since) = presence else { return }
        let start = max(since, manualLockAt ?? since)
        if now.timeIntervalSince(start) >= rearm {
            manualHold = false
        }
    }

    /// 螢幕被解鎖（不論是誰解的）：清除手動鎖定的保留。
    public mutating func screenDidUnlock() {
        manualHold = false
        manualLockAt = nil
        lastAttemptAt = nil
    }

    public mutating func unlockSucceeded() {
        failures = 0
    }

    public mutating func unlockAttemptFailed() {
        failures += 1
        if failures == Self.maximumFailures { hasRecheckedPassword = false }
    }

    /// 使用者重新設定密碼或手動恢復自動解鎖。
    public mutating func resetFailures() {
        failures = 0
    }

    /// 失敗停用後驗證存著的密碼，結果怎麼處理。
    public enum PasswordRecheck: Sendable, Equatable {
        /// 密碼沒問題，已恢復自動解鎖。
        case resumed
        /// 登入密碼改過了：維持停用，提醒使用者重新輸入（每次停用只會回報一次）。
        case passwordChanged
    }

    /// 使用者自己解鎖之後呼叫：這次該不該在背景驗證一次存著的密碼。回傳 true 就算用掉這次停用的唯一一次機會。
    /// 只驗一次：密碼真的錯時，每驗一次就多一筆系統的登入失敗紀錄，公司管理的 Mac 可能有次數上限。
    public mutating func beginPasswordRecheck(at now: Date, calendar: Calendar = .current) -> Bool {
        guard isBlockedByFailures, !hasRecheckedPassword,
              recoveries(on: now, calendar: calendar) < Self.maximumRecoveriesPerDay else { return false }
        hasRecheckedPassword = true
        return true
    }

    /// 驗證結果出來了。回傳 nil 表示等待期間使用者已經自己恢復或重設密碼，不用再做什麼。
    public mutating func didRecheckPassword(isCorrect: Bool, at now: Date, calendar: Calendar = .current) -> PasswordRecheck? {
        guard isBlockedByFailures else { return nil }
        guard isCorrect else { return .passwordChanged }
        recoveriesToday = recoveries(on: now, calendar: calendar) + 1
        recoveryDay = now
        resetFailures()
        return .resumed
    }

    private func recoveries(on now: Date, calendar: Calendar) -> Int {
        guard let recoveryDay, calendar.isDate(recoveryDay, inSameDayAs: now) else { return 0 }
        return recoveriesToday
    }

    public func shouldLock(lockEnabled: Bool, screenLocked: Bool, at now: Date) -> Bool {
        lockEnabled && !screenLocked && !isPaused(at: now)
    }

    public func shouldAttemptUnlock(canUnlock: Bool, screenLocked: Bool, at now: Date) -> Bool {
        canUnlock && screenLocked && unlockBlocker(at: now) == nil
    }

    /// 自動解鎖現在被什麼擋住；nil 表示可以試。
    func unlockBlocker(at now: Date) -> UnlockBlocker? {
        if isPaused(at: now) { return .paused }
        if isBlockedByFailures { return .stoppedAfterFailures }
        if manualHold { return .lockedByYou }
        // 取絕對值：系統時間往回調時，不要一直擋到時間追上來
        if let last = lastAttemptAt, abs(now.timeIntervalSince(last)) < Self.attemptCooldown { return .justTried }
        return nil
    }

    public mutating func didAttemptUnlock(at now: Date) {
        lastAttemptAt = now
    }

    /// 這次嘗試在打字之前就停了（訊號變弱、還沒確認到人）：不算用掉，下一筆訊號夠強就能馬上再試。
    /// 間隔是用來擋連續打錯密碼的，沒打字就不需要擋。失敗停用與手動鎖定的保留不受影響。
    public mutating func cancelAttempt() {
        lastAttemptAt = nil
    }
}
