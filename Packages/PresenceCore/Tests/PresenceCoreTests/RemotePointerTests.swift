import CoreGraphics
import Foundation
import Testing
@testable import PresenceCore

struct CursorBoundsTests {
    private let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
    /// 外接螢幕在右邊，比筆電高，往上多出一截（主螢幕左上角是 0,0，所以 y 是負的）。
    private let external = CGRect(x: 1512, y: -200, width: 1920, height: 1080)

    @Test func aPointOnAScreenStaysPut() {
        let point = CGPoint(x: 500, y: 400)
        #expect(CursorBounds.clamp(point, to: [laptop]) == point)
    }

    @Test func thePointerStopsAtTheScreenEdge() {
        #expect(CursorBounds.clamp(CGPoint(x: -50, y: 400), to: [laptop]) == CGPoint(x: 0, y: 400))
        #expect(CursorBounds.clamp(CGPoint(x: 2000, y: 400), to: [laptop]).x < 1512)
        #expect(CursorBounds.clamp(CGPoint(x: 500, y: 5000), to: [laptop]).y < 982)
    }

    @Test func thePointerCrossesToTheNextScreen() {
        let point = CGPoint(x: 1600, y: 100)
        #expect(CursorBounds.clamp(point, to: [laptop, external]) == point)
    }

    /// 兩個螢幕高度不同：筆電右上方那塊沒有螢幕，游標要停在最近的螢幕上，不能跑到看不見的地方。
    @Test func theGapBetweenScreensIsNotReachable() {
        let clamped = CursorBounds.clamp(CGPoint(x: 1400, y: -100), to: [laptop, external])
        #expect(laptop.contains(clamped) || external.contains(clamped))
    }

    @Test func noScreensLeavesThePointAlone() {
        let point = CGPoint(x: 500, y: 400)
        #expect(CursorBounds.clamp(point, to: []) == point)
    }
}

struct ScrollMomentumTests {
    @Test func aSlowLiftHasNoMomentum() {
        #expect(ScrollMomentum(vx: 10, vy: -20) == nil)
    }

    @Test func aFlickKeepsGoingInTheSameDirection() throws {
        var momentum = try #require(ScrollMomentum(vx: 0, vy: 1000))
        let stepStep = momentum.step(elapsed: 1.0 / 60)
        let step = try #require(stepStep)
        #expect(step.dy > 0)
        #expect(step.dx == 0)
    }

    @Test func itSlowsDownOverTime() throws {
        var momentum = try #require(ScrollMomentum(vx: 0, vy: 1000))
        let firstStep = momentum.step(elapsed: 1.0 / 60)
        let first = try #require(firstStep)
        for _ in 0..<20 { _ = momentum.step(elapsed: 1.0 / 60) }
        let laterStep = momentum.step(elapsed: 1.0 / 60)
        let later = try #require(laterStep)
        #expect(later.dy < first.dy)
    }

    @Test func itEventuallyStops() throws {
        var momentum = try #require(ScrollMomentum(vx: 300, vy: 3000))
        var steps = 0
        while momentum.step(elapsed: 1.0 / 60) != nil, steps < 2000 { steps += 1 }
        #expect(steps < 300)   // 五秒內停下來
    }

    @Test func aFasterFlickTravelsFarther() throws {
        func distance(_ speed: Double) throws -> Double {
            var momentum = try #require(ScrollMomentum(vx: 0, vy: speed))
            var total = 0.0
            while let step = momentum.step(elapsed: 1.0 / 60) { total += step.dy }
            return total
        }
        #expect(try distance(2000) > distance(500))
    }
}

struct PointerSmootherTests {
    /// 120Hz 的畫面更新，相位故意跟手機錯開。
    private static let tick = 1.0 / 120
    /// 手機和 Mac 的時鐘差：不能影響結果。
    private static let clockGap = 3.7

    private struct Packet {
        var sentAt, arrivesAt, dx: Double
    }

    /// 手機以 `rate` 次／秒送等速移動（720 點／秒），藍牙每 `interval` 秒才一次把累積的送到；
    /// `dropEvery` 是每幾次連線事件掉一次（要等下一次才送到）。
    private func packets(interval: Double = 0.03, rate: Double = 120, seconds: Double = 1, dropEvery: Int? = nil) -> [Packet] {
        (0..<Int(seconds * rate)).map { index in
            let sent = Double(index) / rate
            var event = Int((sent / interval).rounded(.up)) + 1
            if let dropEvery, event % dropEvery == 0 { event += 1 }
            return Packet(sentAt: sent, arrivesAt: Double(event) * interval + 0.002 + Self.clockGap, dx: 720 / rate)
        }
    }

    private func play(_ packets: [Packet], until end: Double) -> [(time: Double, dx: Double)] {
        var smoother = PointerSmoother()
        var steps: [(time: Double, dx: Double)] = []
        var pending = packets
        var time = Self.clockGap + 0.0031
        while time < Self.clockGap + end {
            while let next = pending.first, next.arrivesAt <= time {
                smoother.add(dx: next.dx, dy: 0, sentAt: next.sentAt, at: next.arrivesAt)
                pending.removeFirst()
            }
            if let step = smoother.step(at: time), step.dx != 0 { steps.append((time - Self.clockGap, step.dx)) }
            time += Self.tick
        }
        return steps
    }

    /// 平均步距、95% 的步距偏離多少、最大偏離多少。
    private func spread(_ steps: [(time: Double, dx: Double)]) -> (mean: Double, typical: Double, worst: Double) {
        let settled = steps.filter { $0.time > 0.35 && $0.time < 0.9 }.map(\.dx)
        let mean = settled.reduce(0, +) / Double(max(settled.count, 1))
        let off = settled.map { abs($0 - mean) / mean }.sorted()
        return (mean, off[Int(Double(off.count) * 0.95)], off.last ?? 1)
    }

    /// 手感的核心：手指等速，游標就要等速。判斷順不順要看速度穩不穩，不是更新幾次。
    /// 第一版更新 123 次／秒，步距卻是 11、7、4、3、8、5、3、2（鋸齒），使用者說很不順。
    @Test func aSteadySwipeMovesAtASteadySpeed() {
        let (mean, typical, worst) = spread(play(packets(), until: 1.3))
        #expect(abs(mean - 6) < 0.3)      // 720 點／秒 ÷ 120 = 每步 6 點
        #expect(typical < 0.05)
        #expect(worst < 0.25)             // 偶爾一格（8 毫秒）小一點看不出來；鋸齒時這裡是 80% 以上
    }

    /// 藍牙掉一次、晚 30 毫秒到：速度也不能變。第二版用到達時間估速度，晚到的那批會被算成太快。
    @Test func aLateBatchDoesNotChangeTheSpeed() {
        let (_, typical, worst) = spread(play(packets(dropEvery: 7), until: 1.3))
        #expect(typical < 0.05)
        #expect(worst < 0.25)
    }

    /// 手機一批併了幾筆（藍牙忙的時候）：時間照最後一筆算，速度還是對的。
    @Test func mergedSamplesKeepTheirSpeed() {
        let (mean, typical, worst) = spread(play(packets(rate: 60), until: 1.3))
        #expect(abs(mean - 6) < 0.3)
        #expect(typical < 0.05)
        #expect(worst < 0.25)
    }

    /// 平滑只改時間，不改位置。
    @Test func everyPointIsDelivered() {
        let total = play(packets(seconds: 0.5), until: 1.5).map(\.dx).reduce(0, +)
        #expect(abs(total - 360) < 0.001)
    }

    /// 手指停了游標也要馬上停，不能滑很久。
    @Test func itStopsSoonAfterTheFingerStops() {
        let steps = play(packets(seconds: 0.5), until: 1.5)
        #expect((steps.last?.time ?? 1.5) < 0.5 + 0.09)
    }

    /// 連線間隔變短時，延遲也要跟著變短。
    @Test func fasterBatchesMeanLessLag() {
        let steps = play(packets(interval: 0.015, seconds: 2), until: 3)
        #expect((steps.last?.time ?? 3) < 2 + 0.06)
    }

    /// 手指停了幾秒再動：這一筆不能被攤在停的那幾秒裡慢慢走，後面的也不能跟著排隊。
    /// 2026-11-07 實機抓到的：游標每步只走 0.1 點，要好幾秒才走完。
    @Test func aPauseDoesNotStretchTheNextMove() {
        var smoother = PointerSmoother()
        var now = Self.clockGap
        for index in 0..<30 {
            let sent = Double(index) / 120
            smoother.add(dx: 6, dy: 0, sentAt: sent, at: Self.clockGap + sent + 0.01)
        }
        now += 1
        while smoother.step(at: now) != nil { now += Self.tick }
        now += 5
        // 五秒後再動一下
        var total = 0.0
        for index in 0..<12 {
            let sent = 6 + Double(index) / 120
            smoother.add(dx: 6, dy: 0, sentAt: sent, at: Self.clockGap + sent + 0.01)
        }
        var time = Self.clockGap + 6.01
        while time < Self.clockGap + 6.3 {
            total += smoother.step(at: time)?.dx ?? 0
            time += Self.tick
        }
        #expect(abs(total - 72) < 0.001)
    }

    /// 手指一動，游標也要很快動，不能等太久。
    @Test func movementStartsQuickly() {
        var smoother = PointerSmoother()
        smoother.add(dx: 20, dy: 0, sentAt: 0, at: Self.clockGap)
        var moved = false
        for tick in 0..<10 where !moved {
            moved = (smoother.step(at: Self.clockGap + Double(tick) * Self.tick)?.dx ?? 0) > 0
            if moved { #expect(Double(tick) * Self.tick < 0.07) }
        }
        #expect(moved)
    }

    @Test func nothingPendingMeansNoStep() {
        var smoother = PointerSmoother()
        #expect(smoother.step(at: 0) == nil)
    }

    /// 還在等著播放時不是走完了，呼叫端要繼續問。
    @Test func waitingIsNotFinished() {
        var smoother = PointerSmoother()
        smoother.add(dx: 20, dy: 0, sentAt: 0, at: 0)
        #expect(smoother.step(at: 0.001) != nil)
    }

    /// 點擊前要先走完，否則會點在還沒到的地方。
    @Test func flushHandsOverEverythingLeft() {
        var smoother = PointerSmoother()
        smoother.add(dx: 30, dy: 10, sentAt: 0, at: 0)
        let first = smoother.step(at: 0.05)
        let rest = smoother.flush()
        #expect(abs((first?.dx ?? 0) + (rest?.dx ?? 0) - 30) < 0.0001)
        #expect(abs((first?.dy ?? 0) + (rest?.dy ?? 0) - 10) < 0.0001)
        #expect(smoother.step(at: 0.1) == nil)
    }

    @Test func flushWithNothingPendingIsNil() {
        var smoother = PointerSmoother()
        #expect(smoother.flush() == nil)
    }
}
