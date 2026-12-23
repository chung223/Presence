import Foundation

/// 「想解鎖」的意圖。「走回來了」只會回報一次，那一刻沒解成（等手錶時訊號剛好變弱）以前就默默放棄；
/// 有了意圖，之後每收到一筆訊號都能重新評估，直到解開、離開或過期。
///
/// 它只決定「要不要再試一次」，不放寬任何條件：每次重試都要走完整的等待、複查與 iPhone 確認。
/// 重試時省掉等待不會比較快，隔壁房誤解鎖卻會變多（模擬 17.8% → 22.4%）。
public struct UnlockIntent: Sendable, Equatable {
    public enum Source: String, Sendable, Codable {
        /// 判定走回來了。
        case arrived
        /// 螢幕亮起：你碰了鍵盤或滑鼠。Presence 自己叫醒的不算，呼叫端要先分清楚。
        case displayWoke

        public var lifetime: TimeInterval {
            switch self {
            case .arrived: 60
            case .displayWoke: 10
            }
        }
    }

    /// 螢幕亮起後多按這麼多下，就當作使用者自己在打密碼。
    /// 不是 1：第一下可能就是叫醒螢幕的那下，不一定算在基準裡。
    private static let keysMeaningTyping: Int32 = 2

    public private(set) var deadline: Date?
    /// 使用者自己在打密碼：這次螢幕亮著的期間都不自動打字。
    /// 只看「剛剛有沒有按鍵」不夠：打到一半停一下，Presence 就會把整串密碼接在後面送出去。
    public private(set) var yieldedToUser = false
    private var keyBaseline: UInt32?
    private var hasNotedWeakSignal = false

    public init() {}

    public func isActive(at now: Date) -> Bool {
        // 剩下的時間比最長的意圖還久，就是系統時間被往回調了，當作過期
        deadline.map { now < $0 && $0.timeIntervalSince(now) <= Source.arrived.lifetime } ?? false
    }

    /// 開始（或延長）。已經有意圖時截止時間取較晚的：剛走回來又碰了鍵盤，不會把 60 秒縮成 10 秒。
    public mutating func begin(_ source: Source, at now: Date) {
        guard !yieldedToUser else { return }
        if !isActive(at: now) { clear() }
        let end = now.addingTimeInterval(source.lifetime)
        deadline = max(deadline ?? end, end)
    }

    /// 不想解鎖了：判定離開、手動鎖定、暫停、系統睡眠。按鍵的基準留著，螢幕還亮著就還要防。
    public mutating func clear() {
        deadline = nil
        hasNotedWeakSignal = false
    }

    /// 螢幕暗掉或已經解鎖：連同按鍵的基準一起忘掉。
    public mutating func reset() {
        self = UnlockIntent()
    }

    /// 要不要寫一筆「訊號變弱，等下一次確認」。每個意圖只有第一次是 true，不然每次重試都寫一筆。
    public mutating func shouldNoteWeakSignal() -> Bool {
        guard deadline != nil, !hasNotedWeakSignal else { return false }
        hasNotedWeakSignal = true
        return true
    }

    // MARK: - 使用者自己在打字

    /// 螢幕亮起、或剛鎖上而螢幕還亮著時呼叫，記下實體按鍵的累計次數當基準。
    /// 已經有基準就不換：外接螢幕會晚一點再報一次亮起，那時使用者可能已經打了幾個字。
    public mutating func watchKeys(from keyCount: UInt32) {
        if keyBaseline == nil { keyBaseline = keyCount }
    }

    /// Presence 自己打完字後呼叫：模擬的按鍵也會算進累計次數，不能當成使用者按的。
    public mutating func ignoreOwnKeys(upTo keyCount: UInt32) {
        if keyBaseline != nil { keyBaseline = keyCount }
    }

    /// 等待期間與打第一段字之前都要檢查。回傳 true 就停手，而且不算失敗；意圖會一併清掉。
    public mutating func yieldIfUserTyped(keyCount: UInt32) -> Bool {
        if yieldedToUser { return true }
        guard let keyBaseline, Self.isUserTyping(baseline: keyBaseline, current: keyCount) else { return false }
        yieldedToUser = true
        clear()
        return true
    }

    /// 只按了一下鍵（多半是坐下時習慣按空白鍵）：那個字可能留在密碼欄，要先刪掉再打密碼，否則一定錯。
    /// 那一下若只是叫醒螢幕、沒有打進去，多刪一次也沒有影響。
    public func hasStrayKey(keyCount: UInt32) -> Bool {
        guard let keyBaseline else { return false }
        return (1..<Self.keysMeaningTyping).contains(Int32(bitPattern: keyCount &- keyBaseline))
    }

    /// 累計次數繞回 0 時照樣算得對；比基準還少（讀取失敗回 0）不能當成按了很多下，否則會一直讓著不解鎖。
    static func isUserTyping(baseline: UInt32, current: UInt32) -> Bool {
        Int32(bitPattern: current &- baseline) >= keysMeaningTyping
    }
}
