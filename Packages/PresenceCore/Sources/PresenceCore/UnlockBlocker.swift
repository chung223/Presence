import Foundation

/// 這次沒自動解鎖，是因為什麼。站在鎖定畫面前的人只會覺得「怎麼不動」，解開後要能告訴他原因。
public enum UnlockBlocker: String, Sendable, Codable, CaseIterable {
    /// 沒開自動解鎖。
    case turnedOff
    case paused
    /// 情境規則（信任的網路、時段…）連自動解鎖一起暫停。
    case suspended
    /// 連續失敗，已停止自動解鎖。
    case stoppedAfterFailures
    /// 你自己鎖的，要離開夠久才會自動解鎖。
    case lockedByYou
    case noAccessibility
    case noPassword
    /// 鑰匙圈不讓 Presence 讀密碼。
    case passwordUnreadable
    /// 沒開「靠近時喚醒螢幕」，在等你自己叫醒螢幕。
    case displayAsleep
    case weakSignal
    case phoneNotConnected
    case phoneNoResponse
    /// 剛剛才試過。
    case justTried
    /// 你自己在打密碼，所以讓給你。
    case userTyping
    case displayDidNotWake
    /// 打了密碼但沒解開。
    case typingFailed

    /// 值得在解開後告訴使用者的。其他的不是他自己設的、就是他自己做的，或只是還在等，說了是多話。
    public var isWorthTelling: Bool {
        switch self {
        case .turnedOff, .paused, .suspended, .displayAsleep, .justTried, .userTyping: false
        case .stoppedAfterFailures, .lockedByYou, .noAccessibility, .noPassword, .passwordUnreadable,
             .weakSignal, .phoneNotConnected, .phoneNoResponse, .displayDidNotWake, .typingFailed: true
        }
    }
}

/// 開始自動解鎖之前要看的條件，`Automation` 自己知道的除外。預設值都是「沒問題」。
public struct UnlockConditions: Sendable {
    public var unlockEnabled = true
    /// 情境規則符合、而且設定成連解鎖也暫停。
    public var suspendedByContext = false
    /// 只喚醒螢幕、交給手錶或 Touch ID 的模式不打密碼，下面幾項都不用看。
    public var typesPassword = true
    public var accessibilityGranted = true
    public var hasPassword = true
    /// 訊號足以解鎖（`PresenceGroup.canUnlock`）。
    public var isClose = true
    public var displayAsleep = false
    public var wakesDisplay = true
    /// 一分鐘內剛確認過 iPhone 沒連上或沒回應，而且它之後也沒有再連上。
    public var recentPhoneProblem: UnlockBlocker?

    public init() {}
}

extension Automation {
    /// 現在能不能開始自動解鎖；nil 表示可以。只負責說明，不放寬 `shouldAttemptUnlock` 的任何條件。
    /// 同時有好幾個原因時，先說「就算走近也沒用」的那個：手動鎖定時說訊號太弱，只會讓人白白靠過去。
    public func unlockBlocker(under conditions: UnlockConditions, at now: Date) -> UnlockBlocker? {
        guard conditions.unlockEnabled else { return .turnedOff }
        if conditions.suspendedByContext { return .suspended }
        let own = unlockBlocker(at: now)
        if let own, own != .justTried { return own }
        if conditions.typesPassword {
            if !conditions.accessibilityGranted { return .noAccessibility }
            if !conditions.hasPassword { return .noPassword }
        }
        if !conditions.isClose { return .weakSignal }
        if conditions.typesPassword {
            if conditions.displayAsleep, !conditions.wakesDisplay { return .displayAsleep }
            if let problem = conditions.recentPhoneProblem { return problem }
        }
        return own
    }
}

/// 「剛才沒自動解鎖：…」要顯示哪一句、還要不要顯示。只留在記憶體。
public struct MissedUnlock: Sendable, Equatable {
    private struct Note: Sendable, Equatable {
        let blocker: UnlockBlocker
        let at: Date
    }

    /// 沒解成之後這麼久內自己解鎖，才算「回來卻要自己解」；更久以前的原因已經無關。
    private static let relevance: TimeInterval = 120
    /// 同一個原因這麼久內只通知一次：坐在鎖著的 Mac 前、iPhone 一直沒連上時，每分鐘都會再試一次。
    private static let notifyInterval: TimeInterval = 600

    private var latest: Note?
    private var shown: Note?
    private var notifiedAt: [UnlockBlocker: Date] = [:]

    public init() {}

    /// 每次沒能自動解鎖時呼叫。
    public mutating func note(_ blocker: UnlockBlocker, at now: Date) {
        guard blocker.isWorthTelling else { return }
        latest = Note(blocker: blocker, at: now)
    }

    /// 螢幕解開了。`automatically`：Presence 打字，或等候期間由手錶、Touch ID 解開。
    public mutating func didUnlock(automatically: Bool, at now: Date) {
        shown = automatically ? nil : latest.flatMap { now.timeIntervalSince($0.at) <= Self.relevance ? $0 : nil }
        latest = nil
    }

    /// 總覽要顯示的原因。隔天自動消失，下次順利自動解鎖也會消失。
    public func message(at now: Date, calendar: Calendar = .current) -> UnlockBlocker? {
        shown.flatMap { calendar.isDate($0.at, inSameDayAs: now) ? $0.blocker : nil }
    }

    /// 要不要為這個原因發通知；回傳 true 就記下這次。
    public mutating func shouldNotify(_ blocker: UnlockBlocker, at now: Date) -> Bool {
        if let last = notifiedAt[blocker], now.timeIntervalSince(last) < Self.notifyInterval { return false }
        notifiedAt[blocker] = now
        return true
    }
}
