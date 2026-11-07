import CoreGraphics
import Foundation

/// 手機當觸控板時，游標不能跑到沒有螢幕的地方（看不見，也拉不回來）。
///
/// 座標跟 `CGDisplayBounds` 一樣：原點在主螢幕左上角，主螢幕上方或左邊的螢幕是負的。
public enum CursorBounds {
    /// 在某個螢幕上就原樣回傳；不在任何螢幕上就移到最近的螢幕邊緣。
    public static func clamp(_ point: CGPoint, to screens: [CGRect]) -> CGPoint {
        guard !screens.isEmpty else { return point }
        if screens.contains(where: { $0.contains(point) }) { return point }
        let candidates = screens.map { screen in
            // CGRect.contains 不含右邊和下面的邊，留一點點才算在螢幕上
            CGPoint(x: min(max(point.x, screen.minX), screen.maxX - 1), y: min(max(point.y, screen.minY), screen.maxY - 1))
        }
        return candidates.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }
}

/// 手指離開後繼續滑一段，然後慢慢停下來。在 Mac 上算：藍牙不用一直送，也不會因為封包間隔不平均而抖動。
public struct ScrollMomentum: Sendable {
    /// 速度（點／秒）低於這個就不滑、或停下來。
    private static let stopSpeed = 40.0
    /// 速度每過這麼多秒剩下 1/e；跟 iOS 捲動的手感差不多。
    private static let decay = 0.42

    private var vx: Double
    private var vy: Double

    /// 手指離開時太慢就是 nil：沒有慣性。
    public init?(vx: Double, vy: Double) {
        guard hypot(vx, vy) >= Self.stopSpeed else { return nil }
        self.vx = vx
        self.vy = vy
    }

    /// 過了 `elapsed` 秒要捲多少；回傳 nil 表示已經停了。
    public mutating func step(elapsed: Double) -> (dx: Double, dy: Double)? {
        let factor = exp(-elapsed / Self.decay)
        vx *= factor
        vy *= factor
        guard hypot(vx, vy) >= Self.stopSpeed else { return nil }
        return (vx * elapsed, vy * elapsed)
    }
}

/// 讓游標走得順：手指等速，游標就等速。做法跟視訊通話的抖動緩衝一樣。
///
/// 藍牙約 30 毫秒才來一批（2026-11-07 在 iPhone 18 Pro 與 MacBook Pro 上實測，要求低延遲也一樣），而且會晚到，
/// 到達的時間不可靠。可靠的是手機標的時間，所以照手機的時間線重播，整段固定往後延一點，
/// 延遲的長度剛好蓋過藍牙的抖動：每一筆在它該走的那段時間裡均勻走完。
///
/// 走過的路：
/// - 每步走剩下的 35%：更新 123 次／秒，步距卻是 11、7、4、3、8、5、3、2（鋸齒），使用者說很不順。
/// - 用到達時間估速度：鋸齒沒了，但晚到的那批內容比較多，速度被高估，步距在 3 到 8 之間晃。
///
/// 判斷順不順要看速度穩不穩，不是更新幾次。
public struct PointerSmoother: Sendable {
    /// 一段要走的量，在 start 到 end 之間均勻走完。時間都是 Mac 的時鐘。
    private struct Segment: Sendable {
        var dx, dy, start, end: Double
    }

    /// 延遲的範圍：太短批次晚到時會停一下，太長跟不上手。
    private static let delays = 0.016...0.08
    /// 除了抖動和一段的長度，再多留一點。
    private static let margin = 0.002
    /// 畫面一格。
    private static let frame = 1.0 / 120
    /// 隔這麼久才動表示手指停過，是新的動作，不接著上一段。
    private static let pause = 0.05
    /// 兩邊的時鐘會慢慢飄：最短傳輸時間每秒放寬這麼多，才不會一直用很久以前的值。
    private static let drift = 0.001
    /// 抖動的峰值保持這麼久才開始下降：一直衰減再被下一個峰值拉回去，延遲本身就會造成速度起伏。
    private static let hold = 1.0
    /// 連線變順之後，峰值每一筆下降一點，延遲跟著變短。
    private static let settle = 0.995
    /// 延遲變短時平常最多只加快這麼多，看不出來；真的晚到才用兩倍速趕上。
    private static let gentle = 0.97

    private var segments: [Segment] = []
    /// 手機時鐘換成 Mac 時鐘要加多少（時鐘差加上最短的傳輸時間）。
    private var transit: Double?
    private var jitter = 0.035
    private var jitterPeak = -Double.infinity
    /// 一段的長度（最近的峰值）。一段要在它開始之前收到，所以延遲要蓋過抖動加上這個長度。
    private var span = 0.017
    private var spanPeak = -Double.infinity
    private var lastArrival: Double?
    private var lastSent: Double?
    private var lastEnd: Double?

    public init() {}

    /// `sentAt` 是手機標的時間（手指動的時候），`now` 是 Mac 收到的時間，兩個時鐘不用對齊。
    public mutating func add(dx: Double, dy: Double, sentAt: Double, at now: Double) {
        let lag = now - sentAt
        let shortest = min(lag, transit.map { $0 + (now - (lastArrival ?? now)) * Self.drift } ?? lag)
        transit = shortest
        lastArrival = now
        Self.track(lag - shortest, peak: &jitter, at: &jitterPeak, now: now)
        let elapsed = lastSent.map { sentAt - $0 } ?? Self.frame
        lastSent = sentAt
        if elapsed <= Self.pause { Self.track(elapsed, peak: &span, at: &spanPeak, now: now) }
        let delay = min(max(jitter + span + Self.margin, Self.delays.lowerBound), Self.delays.upperBound)

        var end = sentAt + shortest + delay
        // 手指停過的話，這一段只算一小段：不能把停的那幾秒也算進去
        let length = elapsed <= Self.pause ? max(elapsed, 0) : Self.frame
        var start = end - length
        if elapsed <= Self.pause, let lastEnd { start = max(start, lastEnd) }
        // 下限不能是一格畫面：每段都至少走一格的話，時間線永遠趕不回來，延遲只增不減
        let late = start < now
        start = max(start, now)
        end = max(end, start + max(length * (late ? 0.5 : Self.gentle), 0.002))
        lastEnd = end
        segments.append(Segment(dx: dx, dy: dy, start: start, end: end))
    }

    private static func track(_ value: Double, peak: inout Double, at time: inout Double, now: Double) {
        if value >= peak {
            peak = value
            time = now
        } else if now - time > hold {
            peak *= settle
        }
    }

    /// 到 `time` 這一刻要走多少；全部走完回傳 nil，還在等就回傳 0。
    public mutating func step(at time: Double) -> (dx: Double, dy: Double)? {
        guard !segments.isEmpty else { return nil }
        var moved = (dx: 0.0, dy: 0.0)
        while let first = segments.first, first.start < time {
            let share = min((time - first.start) / max(first.end - first.start, 0.0001), 1)
            moved.dx += first.dx * share
            moved.dy += first.dy * share
            if share >= 1 {
                segments.removeFirst()
            } else {
                segments[0].dx -= first.dx * share
                segments[0].dy -= first.dy * share
                segments[0].start = time
                break
            }
        }
        return moved
    }

    /// 把還沒走的一次給出來（要點擊之前）。
    public mutating func flush() -> (dx: Double, dy: Double)? {
        guard !segments.isEmpty else { return nil }
        let rest = segments.reduce((dx: 0.0, dy: 0.0)) { (dx: $0.dx + $1.dx, dy: $0.dy + $1.dy) }
        segments = []
        lastEnd = nil
        return rest
    }
}
