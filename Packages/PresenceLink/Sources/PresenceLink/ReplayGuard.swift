import Foundation

/// 擋掉重送的指令：時間差超過視窗的不收，同一個指令編號只收一次。
public struct ReplayGuard: Sendable {
    public var window: TimeInterval
    private var seen: [UUID: Date] = [:]
    /// 被拒絕的指令與原因：重送時要回一樣的結果，不能變成「成功」。
    private var refusals: [UUID: String] = [:]

    public init(window: TimeInterval = 60) {
        self.window = window
    }

    public mutating func accept(_ request: LinkRequest, now: Date) -> Bool {
        seen = seen.filter { now.timeIntervalSince($0.value) < window * 2 }
        refusals = refusals.filter { seen[$0.key] != nil }
        guard abs(now.timeIntervalSince(request.sentAt)) <= window, seen[request.id] == nil else { return false }
        seen[request.id] = now
        return true
    }

    /// 收過、而且還在時限內的同一個指令：手機重連後重送的（上一次的回覆沒送到）。不能再做一次，但可以再回覆。
    public mutating func recordRefusal(_ refusal: String?, for id: UUID) {
        refusals[id] = refusal
    }

    public func refusal(for id: UUID) -> String? {
        refusals[id]
    }

    public func isDuplicate(_ request: LinkRequest, now: Date) -> Bool {
        abs(now.timeIntervalSince(request.sentAt)) <= window && seen[request.id] != nil
    }
}
