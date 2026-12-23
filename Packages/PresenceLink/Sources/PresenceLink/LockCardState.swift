import Foundation

/// 「立即鎖定」按下去之後，按鈕上要顯示什麼。iPhone 與手錶共用。
///
/// 只有 Mac 自己說「鎖著」才算鎖上：Mac 一收到指令就會回覆，那時螢幕還沒鎖（約 0.2 秒後才鎖）。
/// 人已經走遠、以為鎖好了，是最不能沉默的失敗。
///
/// 1. 按下：`press`，同時送 `.lock`，結果交給 `replied`。
/// 2. Mac 每次送來狀態都交給 `received`（只給這次連線收到的，不要給上次存的）。
/// 3. 到了 `nextPoll` 呼叫 `poll`；回傳 true 就送一次 `.status`（時限 `askTimeout`），結果交給 `answered`。
public struct LockCardState: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        /// 剛按下。
        case sending
        /// 按下一陣子還沒有回覆：多半是在連線。
        case searching
        /// Mac 收到了，等它真的鎖上。
        case confirming
        /// Mac 說鎖著了；時間是 Mac 上鎖的時間，舊版 Mac 沒有送。
        case locked(Date?)
        case failed(Failure)
    }

    public enum Failure: Sendable, Equatable {
        /// 沒有送到 Mac，或 Mac 不接受；附上原因。
        case notSent(String)
        /// 問過 Mac，螢幕真的沒有鎖。
        case notLocked
        /// 指令送到了，之後問不到 Mac。
        case unsure

        public var message: String {
            switch self {
            case .notSent(let reason): reason
            case .notLocked: String(localized: "Mac 沒有鎖上，請回去看一下", bundle: .module)
            case .unsure: String(localized: "已送出，但不確定有沒有鎖上", bundle: .module)
            }
        }
    }

    /// 按下這麼久還沒回覆，就說正在找 Mac。連著時約 0.1 秒就有回覆。
    public static let searchingAfter: TimeInterval = 1.5
    /// Mac 收到後，這麼久還沒說鎖上就問一次：推送可能掉了。
    static let firstAsk: TimeInterval = 2
    /// 還是沒鎖就等到這時候再問最後一次：設成用螢幕保護程式鎖定的 Mac，本來就要 3 秒以上。
    static let lastAsk: TimeInterval = 6
    /// 問 Mac 的那一次最多等多久。要比兩次詢問的間隔短，不然會拖到第二次。
    public static let askTimeout: TimeInterval = 3

    public private(set) var phase = Phase.idle
    private var since = Date.distantPast
    private var asks = 0
    private var asking = false

    public init() {}

    /// 正在等：圖示換成轉圈，再按一次先忽略。
    public var isBusy: Bool {
        switch phase {
        case .sending, .searching, .confirming: true
        case .idle, .locked, .failed: false
        }
    }

    public var isLocked: Bool {
        if case .locked = phase { return true }
        return false
    }

    /// 按鈕標題下面那行字；nil 就照平常的（Mac 的名稱）。
    public func detail(now: Date) -> String? {
        switch phase {
        case .idle, .sending: nil
        case .searching: String(localized: "正在尋找 Mac", bundle: .module)
        // 平常一眨眼就鎖上了，問過一次還沒鎖才值得說
        case .confirming: asks > 0 ? String(localized: "正在等 Mac 鎖上", bundle: .module) : nil
        case .locked(let at): at.map { StatusClock.text($0, now: now) }
        case .failed(let failure): failure.message
        }
    }

    /// 已經鎖著也可以再按，照樣送。
    public mutating func press(at now: Date) {
        phase = .sending
        since = now
        asks = 0
        asking = false
    }

    /// `.lock` 指令的結果。
    public mutating func replied(_ result: Result<LinkStatus, LinkCentral.Failure>, at now: Date) {
        guard phase == .sending || phase == .searching else {
            // 還在等回覆時 Mac 已經說鎖上了：回覆可能是鎖上之前寫的，不要倒退
            return
        }
        switch result {
        case .failure(let failure):
            phase = .failed(.notSent(failure.message))
        case .success(let status):
            if let refusal = status.refusalMessage {
                phase = .failed(.notSent(refusal))
            } else if status.locked {
                phase = .locked(status.mac?.lastLockedAt)
            } else {
                phase = .confirming
                since = now
            }
        }
    }

    /// Mac 送來的狀態。平常也要一直給：在 Mac 上鎖定或解鎖時，按鈕會跟著變。
    public mutating func received(_ status: LinkStatus) {
        if status.locked {
            phase = .locked(status.mac?.lastLockedAt)
        } else if isLocked {
            phase = .idle
        } else if phase == .confirming, status.noticeKind == .lockFailed {
            phase = .failed(.notLocked)
        }
    }

    /// 下一次要呼叫 `poll` 的時間；nil 不用。
    public var nextPoll: Date? {
        switch phase {
        case .sending: since.addingTimeInterval(Self.searchingAfter)
        case .confirming where !asking: since.addingTimeInterval(asks == 0 ? Self.firstAsk : Self.lastAsk)
        default: nil
        }
    }

    /// 回傳 true：現在要送一次 `.status` 問 Mac。
    public mutating func poll(at now: Date) -> Bool {
        guard let due = nextPoll, now >= due else { return false }
        if phase == .sending {
            phase = .searching
            return false
        }
        asks += 1
        asking = true
        return true
    }

    /// 問 Mac 的結果。
    public mutating func answered(_ result: Result<LinkStatus, LinkCentral.Failure>) {
        asking = false
        if case .success(let status) = result { received(status) }
        guard phase == .confirming, asks >= 2 else { return }
        if case .success = result { phase = .failed(.notLocked) } else { phase = .failed(.unsure) }
    }

    /// 換配對、離開畫面時回到平常的樣子。鎖著的話，下一則狀態會再變回「已鎖定」。
    public mutating func reset() {
        self = LockCardState()
    }
}
