import Foundation

/// 一次自動解鎖走到哪、每一關在第幾毫秒，收在事件紀錄的細節裡。
/// 「今天怎麼特別慢」「為什麼沒解」要靠它回答，各項等待時間也要用真實紀錄驗收。
///
/// 只存在本機。不記密碼的字數、分幾段、每段花多久：「開始打字」到「解開」之間刻意不再細分。
/// 所有欄位都是選填，缺了或看不懂就當沒有，不能讓一筆細節害整份紀錄讀不回來。
public struct UnlockTrace: Codable, Sendable, Equatable {
    /// 依發生的順序排列。
    public enum Step: String, Codable, Sendable, CaseIterable {
        case displayOn, watchStarted, watchEnded, phoneAnswered, typingStarted, unlocked
    }

    public enum Outcome: String, Codable, Sendable {
        /// Presence 打字解開的。
        case unlocked
        /// Apple Watch 或 Touch ID 先解開了。
        case unlockedBySystem
        case weakSignal
        case phoneNotConnected
        case phoneNoResponse
        case userTyping
        /// 途中螢幕已解鎖或換了畫面，停止輸入。
        case interrupted
        case displayDidNotWake
        /// 打完仍是鎖著。
        case stillLocked
        /// 還在等的時候意圖就過期或取消了（離開、手動鎖定、暫停、睡眠）。
        case cancelled
    }

    public private(set) var source: UnlockIntent.Source?
    public private(set) var startedAt: Date?
    /// 第幾次嘗試。大於 1 代表前面訊號變弱、又等到了。
    public private(set) var attempts: Int?
    /// 各關距離起點幾毫秒。鍵是 `Step` 的 rawValue；用 `steps` 或 `milliseconds(_:)` 讀。
    private var marks: [String: Int]?
    /// iPhone 自己量到的 Mac 訊號。
    public var phoneRSSI: Int?
    /// 決定要解鎖時的中位數與那台的解鎖門檻。
    public private(set) var median: Int?
    public private(set) var threshold: Int?
    public var outcome: Outcome?

    public init(source: UnlockIntent.Source, at now: Date) {
        self.source = source
        startedAt = now
        attempts = 1
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys) -> T? { (try? c.decodeIfPresent(T.self, forKey: key)) ?? nil }
        source = read(.source)
        startedAt = read(.startedAt)
        attempts = read(.attempts)
        marks = read(.marks)
        phoneRSSI = read(.phoneRSSI)
        median = read(.median)
        threshold = read(.threshold)
        outcome = read(.outcome)
    }

    /// 同一個意圖再試一次：時間仍從最初的起點算，前一次走過的關卡清掉，留下的才是最後這次的經過。
    public mutating func beginRetry() {
        attempts = (attempts ?? 1) + 1
        marks = marks?.filter { $0.key == Step.displayOn.rawValue }
        phoneRSSI = nil
        median = nil
        threshold = nil
        outcome = nil
    }

    /// 走到某一關。同一關只記第一次。
    public mutating func mark(_ step: Step, at now: Date) {
        guard let startedAt, marks?[step.rawValue] == nil else { return }
        // 螢幕可能在判定回來之前就亮了，是負的；記成 0，「從起點就亮著」
        let elapsed = max(0, Int((now.timeIntervalSince(startedAt) * 1000).rounded()))
        marks = marks ?? [:]
        marks?[step.rawValue] = elapsed
    }

    public mutating func note(_ evidence: UnlockEvidence?) {
        median = evidence?.median
        threshold = evidence?.threshold
    }

    public func milliseconds(_ step: Step) -> Int? { marks?[step.rawValue] }

    /// 有記到的關卡，照順序排好給畫面用；沒走到的不會出現。
    public var steps: [(step: Step, milliseconds: Int)] {
        Step.allCases.compactMap { step in milliseconds(step).map { (step, $0) } }
    }
}
