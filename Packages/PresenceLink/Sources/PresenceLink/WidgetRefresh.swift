import Foundation

/// 要不要請系統重畫小工具與控制中心。App 在背景時一天大約只有 40～70 次，用完之後 Mac 真的鎖了，小工具也不會變。
///
/// - 看得到的狀態變了（鎖定、暫停、在不在附近、換配對）：立刻重畫。
/// - 只是斷線：先等 20 秒，連回來就當作沒發生。
/// - 控制中心的開關只看有沒有暫停，暫停變了才重整。
///
/// 比的是「上次真的要求重畫時的內容」，不是鑰匙圈裡的：斷線會馬上存進鑰匙圈，拿那份比，連回來又會多重畫一次。
/// 用法：`update` 之後照 `Plan` 做，再把 `stored` 存進 UserDefaults，下次啟動用 `init(stored:)` 接回來。
public struct WidgetRefresh: Sendable {
    /// 斷線等多久才讓小工具寫「未連線」。
    public static let dropDelay: TimeInterval = 20

    public struct Plan: Sendable, Equatable {
        /// 現在就 `WidgetCenter.shared.reloadAllTimelines()`。
        public var timelines = false
        /// 現在就 `ControlCenter.shared.reloadAllControls()`。
        public var controls = false
        /// 到這個時間拿最新的狀態再呼叫一次 `update`；nil 就把等待中的計時取消。
        public var recheckAt: Date?
    }

    private struct Drawn: Codable {
        var content: String
        var connected: Bool
        var paused: Bool
    }

    private var drawn: Drawn?
    private var droppedAt: Date?

    public init(stored: Data? = nil) {
        drawn = stored.flatMap { try? JSONDecoder().decode(Drawn.self, from: $0) }
    }

    public var stored: Data? { drawn.flatMap { try? JSONEncoder().encode($0) } }

    /// `outOfTime`：背景時間快用完了，不能再等，還斷著就現在重畫。
    public mutating func update(_ shared: SharedStatus, at now: Date, outOfTime: Bool = false) -> Plan {
        let next = Drawn(content: shared.widgetContent, connected: shared.connected, paused: shared.isPaused(at: now))
        guard let old = drawn else {
            drawn = next
            return Plan(timelines: true, controls: true)
        }
        var plan = Plan(controls: old.paused != next.paused)
        drawn?.paused = next.paused
        if old.content == next.content, old.connected, !next.connected, !outOfTime {
            let due = (droppedAt ?? now).addingTimeInterval(Self.dropDelay)
            if now < due {
                droppedAt = droppedAt ?? now
                plan.recheckAt = due
                return plan
            }
        }
        droppedAt = nil
        plan.timelines = old.content != next.content || old.connected != next.connected
        if plan.timelines { drawn = next }
        return plan
    }
}

private extension SharedStatus {
    /// 小工具上除了「連著沒有」以外的內容。
    var widgetContent: String {
        var copy = self
        copy.connected = true
        return "\(pairingID?.uuidString ?? "-")|\(copy.widgetSignature)"
    }
}
