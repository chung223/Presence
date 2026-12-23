import Foundation

/// 藍牙斷線、正在自己連回來時，最多留一筆翻頁在等。
///
/// 等連線的指令連回來會照順序全部送出：講者按了沒反應會再按，按三下就翻三頁。所以斷線期間已經有一筆在等，
/// 後面按的就不送。連著的時候不擋，連續翻頁照樣一筆一筆送；但藍牙斷掉後系統要過一會兒才說（畫面上還是連著），
/// 所以前一筆等太久還沒回覆（`slowAfter`）也算斷線。
/// App 裡的按鈕、鎖定畫面、動態島、代手錶送的都要經過同一個。
public struct PresenterTurnGate: Sendable {
    /// 一筆翻頁最多等這麼久，也是送出時給 `LinkCentral.send` 的時限。重連最久約 2.6 秒、驗證 0.3 秒；
    /// 再晚才翻頁，講者已經講到別的地方了。
    public static let expiry: TimeInterval = 3.5

    /// 連著的時候翻頁約 0.1 秒就有回覆。超過這麼久多半已經斷了，只是還不知道。
    static let slowAfter: TimeInterval = 0.6

    public struct Ticket: Sendable, Equatable {
        fileprivate let id: Int
    }

    private var pending: [Int: Date] = [:]
    private var lastID = 0

    public init() {}

    /// 要送翻頁之前呼叫。回傳 nil：已經有一筆在等，這次不要送（也不要顯示成功的動畫）。
    /// 拿到票就送，不管成功或失敗，送完都呼叫 `end`。斷線前送出、還沒收到回覆的那一筆也算在等。
    /// - Parameter connected: `LinkCentral.state == .connected`。不要用 `isRecovering` 反推：它只有 4 秒，之後 App 裡的
    ///   按鈕停用了，鎖定畫面、動態島、手錶還是按得到。
    public mutating func begin(connected: Bool, at now: Date) -> Ticket? {
        pending = pending.filter { (0..<Self.expiry).contains(now.timeIntervalSince($0.value)) }
        if pending.values.contains(where: { !connected || now.timeIntervalSince($0) >= Self.slowAfter }) { return nil }
        lastID += 1
        pending[lastID] = now
        return Ticket(id: lastID)
    }

    public mutating func end(_ ticket: Ticket) {
        pending[ticket.id] = nil
    }
}

/// 雷射筆、聚光燈、螢光筆的位置，這一刻要不要送。
///
/// 每 16 毫秒問一次 `due`，有東西就送；**真的送出去才**呼叫 `didSend`。藍牙忙的時候那一筆會被丟掉，
/// 以前照樣記成已送，手指剛好停住的話，光點要等 1 秒才跳到最後的位置。
public struct PointerSendGate: Sendable {
    /// 兩筆最少隔這麼久，也是迴圈的間隔。再密就會擠到翻頁指令。
    public static let interval: TimeInterval = 0.016
    /// 手指停著不動也要每秒補一筆，Mac 才不會把光點收起來。
    public static let keepAlive: TimeInterval = 1

    private var latest: PointerUpdate?
    private var sent: PointerUpdate?

    public init() {}

    /// 手指移動到新的位置。
    public mutating func move(to update: PointerUpdate) {
        latest = update
    }

    /// 手指離開：忘掉位置（收起光點那筆另外送）。
    public mutating func reset() {
        latest = nil
        sent = nil
    }

    /// 這一刻該送的那一筆，時間已經填成 `now`；不用送是 nil。
    public func due(at now: Date) -> PointerUpdate? {
        guard var update = latest else { return nil }
        update.sentAt = now
        guard let sent else { return update }
        let elapsed = now.timeIntervalSince(sent.sentAt)
        // 時鐘被往回調：不要一直等到追上
        guard elapsed >= 0 else { return update }
        let moved = update.mode != sent.mode || update.x != sent.x || update.y != sent.y || update.stroke != sent.stroke
        // 迴圈睡 16 毫秒，醒來時量到的可能是 15.9：留一點餘地，不然會變成隔一輪才送
        return elapsed >= (moved ? Self.interval * 0.75 : Self.keepAlive) ? update : nil
    }

    public mutating func didSend(_ update: PointerUpdate) {
        sent = update
    }
}
