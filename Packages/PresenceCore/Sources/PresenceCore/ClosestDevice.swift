import Foundation

/// 第一次設定時「把手機貼近 Mac，訊號最強的就是它」：哪一台明顯最強。
///
/// 只用來把那一列標出來，要不要選還是由使用者決定，所以寧可晚一點、也不要標錯：
/// 要比第二名強一大截，而且維持一小段時間。
public struct ClosestDevice: Sendable, Equatable {
    /// 至少要比第二名強這麼多。10 dB 大約是距離差三倍。
    public static let margin = 10
    /// 要連續這麼久都是同一台。
    public static let holdDuration: TimeInterval = 3
    /// 貼著的時候一定比這個強；整屋子都很弱時不該標任何一台。
    public static let minimumRSSI = -60

    private var leader: UUID?
    private var since: Date?

    /// 目前可以標出來的那一台；還不確定是 nil。
    public private(set) var id: UUID?

    public init() {}

    /// 每秒左右呼叫一次，傳入附近每一台目前的訊號。
    @discardableResult
    public mutating func update(_ readings: [UUID: Int], at now: Date) -> UUID? {
        let ranked = readings.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value >= Self.minimumRSSI,
              ranked.count < 2 || best.value - ranked[1].value >= Self.margin else {
            self = ClosestDevice()
            return nil
        }
        // 系統時間往回調時重新計時，不要一直等它追上來
        if leader != best.key || since.map({ now < $0 }) == true {
            leader = best.key
            since = now
            id = nil
        }
        if let since, now.timeIntervalSince(since) >= Self.holdDuration { id = best.key }
        return id
    }
}
