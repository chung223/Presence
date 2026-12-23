import Foundation

/// 送出鎖定之後，確認 Mac 真的鎖上了才說「已鎖定」。
///
/// 鎖上大約要 0.2 秒；以前送出的同一刻就告訴手機，狀態卻還是「沒鎖」，真的沒鎖成時手機也不知道。
/// 送出鎖定後每 0.1 秒問一次 `poll`，收到系統的鎖定通知時也問一次，先到的那次才會回報。
public struct LockConfirmation: Sendable, Equatable {
    public enum Method: Sendable {
        case lockScreen
        /// 先開螢幕保護程式。系統不一定會馬上要求密碼，所以等久一點才改用直接鎖定。
        case screensaver

        /// 這麼久還沒鎖上就再送一次。
        var resendAfter: TimeInterval {
            switch self {
            case .lockScreen: 1.5
            case .screensaver: 3
            }
        }
    }

    public enum Action: Sendable, Equatable {
        case none
        /// 鎖上了：廣播、寫紀錄、發通知。只會回報一次。
        case reportLocked
        /// 直接鎖定螢幕（螢幕保護程式模式也是）。只會要求一次。
        case lockAgain
        /// 還是沒鎖上：告訴使用者。
        case reportFailure
    }

    /// 重送之後再等這麼久仍沒鎖上，就是失敗了。
    private static let failAfterResend: TimeInterval = 1.5

    private let method: Method
    private let sentAt: Date
    private var resentAt: Date?
    private var hasLocked = false
    private var hasGivenUp = false

    public init(method: Method, sentAt: Date) {
        self.method = method
        self.sentAt = sentAt
    }

    /// 不用再定時問了。失敗之後才鎖上的，系統的鎖定通知來時仍可以再問一次。
    public var isFinished: Bool { hasLocked || hasGivenUp }

    /// - Parameter locked: 現在有沒有鎖上；查不到是 nil。查不到時照樣重送（多鎖一次沒有害處），但不說失敗。
    public mutating func poll(locked: Bool?, at now: Date) -> Action {
        if hasLocked { return .none }
        if locked == true {
            hasLocked = true
            return .reportLocked
        }
        guard !hasGivenUp else { return .none }
        if let resentAt {
            guard now.timeIntervalSince(resentAt) >= Self.failAfterResend else { return .none }
            hasGivenUp = true
            return locked == false ? .reportFailure : .none
        }
        guard now.timeIntervalSince(sentAt) >= method.resendAfter else { return .none }
        resentAt = now
        return .lockAgain
    }
}
