import Foundation
import Testing
@testable import PresenceLink

/// 依序餵手指的位置，收集手勢算出來的事件。
private struct Script {
    var gestures = TrackpadGestures()
    var time = 0.0

    mutating func touch(_ fingers: [(Int, Double, Double)], after delay: Double = 0.016) -> [InputEvent] {
        time += delay
        return gestures.update(fingers.map { TrackpadTouch(id: $0.0, x: $0.1, y: $0.2) }, at: time)
    }

    mutating func lift(after delay: Double = 0.016) -> [InputEvent] {
        time += delay
        return gestures.update([], at: time)
    }

    /// 一隻手指從 (x, y) 滑到 (x + dx, y + dy)，分成幾步。
    mutating func slide(id: Int = 1, from start: (Double, Double), by delta: (Double, Double), steps: Int = 8, stepTime: Double = 0.016) -> [InputEvent] {
        var events: [InputEvent] = []
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            events += touch([(id, start.0 + delta.0 * t, start.1 + delta.1 * t)], after: stepTime)
        }
        return events
    }

    /// 幾隻手指一起移動。
    mutating func slideTogether(_ fingers: [(Int, Double, Double)], by delta: (Double, Double), steps: Int = 8, stepTime: Double = 0.016) -> [InputEvent] {
        var events: [InputEvent] = []
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            events += touch(fingers.map { ($0.0, $0.1 + delta.0 * t, $0.2 + delta.1 * t) }, after: stepTime)
        }
        return events
    }
}

private func totalMove(_ events: [InputEvent]) -> (dx: Double, dy: Double) {
    events.reduce((0, 0)) { sum, event in
        if case .move(let dx, let dy) = event { return (sum.0 + dx, sum.1 + dy) }
        return sum
    }
}

private func totalScroll(_ events: [InputEvent]) -> (dx: Double, dy: Double) {
    events.reduce((0, 0)) { sum, event in
        if case .scroll(let dx, let dy, _) = event { return (sum.0 + dx, sum.1 + dy) }
        return sum
    }
}

struct TrackpadTapTests {
    /// 關掉「點一下來點按」：一指點、兩指點都不送點擊，之後馬上滑動也不會變成拖曳。
    @Test func tapsDoNothingWhenTapToClickIsOff() {
        var s = Script()
        s.gestures.tapToClick = false
        s.gestures.tapToDrag = true
        _ = s.touch([(1, 100, 100)])
        #expect(s.lift(after: 0.06).isEmpty)
        _ = s.touch([(1, 100, 100)], after: 0.1)
        let events = s.slide(from: (100, 100), by: (60, 0))
        #expect(!events.contains(.button(.left, down: true)))
        #expect(totalMove(events).dx > 0)
        _ = s.lift()
        _ = s.touch([(1, 100, 100), (2, 160, 100)], after: 1)
        #expect(s.lift(after: 0.06).isEmpty)
    }

    @Test func oneFingerTapIsALeftClick() {
        var s = Script()
        #expect(s.touch([(1, 100, 100)]).isEmpty)
        #expect(s.lift(after: 0.08) == [.click(.left)])
    }

    @Test func holdingTooLongIsNotAClick() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        #expect(s.lift(after: 0.6).isEmpty)
    }

    @Test func aLittleJitterIsStillATap() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.touch([(1, 102, 101)])
        #expect(s.lift(after: 0.05) == [.click(.left)])
    }

    @Test func movingIsNotATap() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.slide(from: (100, 100), by: (40, 0))
        #expect(s.lift().isEmpty)
    }

    @Test func twoFingerTapIsARightClick() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        #expect(s.lift(after: 0.08) == [.click(.right)])
    }

    /// 兩隻手指不會剛好同時碰到、同時離開。
    @Test func twoFingerTapToleratesUnevenTiming() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.touch([(1, 100, 100), (2, 140, 100)], after: 0.03)
        #expect(s.touch([(2, 140, 100)], after: 0.05).isEmpty)
        #expect(s.lift(after: 0.03) == [.click(.right)])
    }

    @Test func twoFingerTapDoesNotAlsoLeftClick() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.touch([(1, 100, 100), (2, 140, 100)], after: 0.03)
        let events = s.lift(after: 0.05)
        #expect(!events.contains(.click(.left)))
    }

    @Test func threeFingerTapDoesNothing() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100), (3, 180, 100)])
        #expect(s.lift(after: 0.08).isEmpty)
    }

    @Test func doubleTapIsTwoClicks() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        #expect(s.lift(after: 0.06) == [.click(.left)])
        _ = s.touch([(1, 102, 100)], after: 0.1)
        #expect(s.lift(after: 0.06) == [.click(.left)])
    }
}

struct TrackpadMoveTests {
    @Test func oneFingerMovesTheCursor() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        let moved = totalMove(s.slide(from: (100, 100), by: (60, -30)))
        #expect(moved.dx > 0)
        #expect(moved.dy < 0)
    }

    @Test func noMoveWhileStillInsideTheTapZone() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        #expect(s.touch([(1, 103, 100)]).isEmpty)
    }

    @Test func fastSwipesTravelFartherThanSlowOnes() {
        var slow = Script()
        _ = slow.touch([(1, 100, 100)])
        let slowDistance = totalMove(slow.slide(from: (100, 100), by: (100, 0), steps: 60)).dx

        var fast = Script()
        _ = fast.touch([(1, 100, 100)])
        let fastDistance = totalMove(fast.slide(from: (100, 100), by: (100, 0), steps: 6)).dx

        #expect(fastDistance > slowDistance * 1.5)
    }

    @Test func trackingSpeedScalesTheMovement() {
        func distance(speed: Double) -> Double {
            var s = Script()
            s.gestures.trackingSpeed = speed
            _ = s.touch([(1, 100, 100)])
            return totalMove(s.slide(from: (100, 100), by: (80, 0))).dx
        }
        #expect(abs(distance(speed: 2) - distance(speed: 1) * 2) < 0.001)
    }

    @Test func accelerationStaysWithinBounds() {
        #expect(PointerAcceleration.gain(speed: 0) == PointerAcceleration.slowest)
        #expect(PointerAcceleration.gain(speed: 1_000_000) == PointerAcceleration.fastest)
        #expect(PointerAcceleration.gain(speed: 300) > PointerAcceleration.gain(speed: 100))
    }
}

struct TrackpadScrollTests {
    @Test func twoFingersScrollInsteadOfMoving() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        let events = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 60))
        #expect(totalMove(events) == (0, 0))
        #expect(totalScroll(events).dy > 0)
    }

    @Test func firstScrollEventBeginsTheOthersContinue() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        let phases = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 60)).compactMap { event -> ScrollPhase? in
            if case .scroll(_, _, let phase) = event { return phase }
            return nil
        }
        #expect(phases.first == .began)
        #expect(phases.dropFirst().allSatisfy { $0 == .changed })
        #expect(phases.count > 2)
    }

    /// 內容跟著手指走；方向相反的「非自然捲動」由 Mac 依系統設定處理。
    @Test func contentFollowsTheFingers() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        let up = totalScroll(s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (-30, -60)))
        #expect(up.dy < 0)
        #expect(up.dx < 0)
    }

    @Test func liftingAfterAFlickKeepsTheVelocity() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        _ = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 120))
        guard case .scrollEnded(_, let vy)? = s.lift().last else {
            Issue.record("手指離開要結束捲動")
            return
        }
        #expect(vy > 200)
    }

    @Test func pausingBeforeLiftingHasNoMomentum() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        _ = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 120))
        #expect(s.lift(after: 0.3) == [.scrollEnded(vx: 0, vy: 0)])
    }

    @Test func liftingOneFingerEndsTheScrollAndDoesNotMoveTheCursor() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        _ = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 60))
        let ended = s.touch([(2, 140, 160)])
        #expect(ended.contains { if case .scrollEnded = $0 { true } else { false } })
        #expect(totalMove(s.slide(id: 2, from: (140, 160), by: (50, 50))) == (0, 0))
        #expect(s.lift().isEmpty)
    }

    @Test func secondFingerWhileMovingSwitchesToScrolling() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.slide(from: (100, 100), by: (40, 0))
        let events = s.slideTogether([(1, 140, 100), (2, 180, 100)], by: (0, 60))
        #expect(totalMove(events) == (0, 0))
        #expect(totalScroll(events).dy > 0)
    }

    @Test func touchingAgainStopsTheMomentum() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        _ = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 120))
        _ = s.lift()
        #expect(s.touch([(1, 100, 100)], after: 0.2) == [.stopScrolling])
    }

    @Test func touchingWithNothingToStopSendsNothing() {
        var s = Script()
        #expect(s.touch([(1, 100, 100)]).isEmpty)
    }
}

struct TrackpadSwipeTests {
    private func swipe(by delta: (Double, Double)) -> [InputEvent] {
        var s = Script()
        let fingers = [(1, 100.0, 200.0), (2, 140.0, 200.0), (3, 180.0, 200.0)]
        _ = s.touch(fingers)
        return s.slideTogether(fingers, by: delta) + s.lift()
    }

    @Test func swipeUpOpensMissionControl() {
        #expect(swipe(by: (0, -120)) == [.gesture(.missionControl)])
    }

    @Test func swipeDownOpensAppExpose() {
        #expect(swipe(by: (0, 120)) == [.gesture(.appExpose)])
    }

    /// 跟 Mac 觸控板一樣：手指往左，換到右邊的桌面。
    @Test func swipeLeftGoesToTheNextSpace() {
        #expect(swipe(by: (-120, 0)) == [.gesture(.nextSpace)])
    }

    @Test func swipeRightGoesToThePreviousSpace() {
        #expect(swipe(by: (120, 0)) == [.gesture(.previousSpace)])
    }

    @Test func aSmallThreeFingerMoveDoesNothing() {
        #expect(swipe(by: (0, -15)).isEmpty)
    }
}

struct TrackpadDragTests {
    /// 點一下，馬上再按住滑動：拖曳。
    private func startDrag(tapToDrag: Bool = true, pause: Double = 0.1) -> (script: Script, events: [InputEvent]) {
        var s = Script()
        s.gestures.tapToDrag = tapToDrag
        _ = s.touch([(1, 100, 100)])
        _ = s.lift(after: 0.06)
        _ = s.touch([(1, 100, 100)], after: pause)
        let events = s.slide(from: (100, 100), by: (60, 0))
        return (s, events)
    }

    /// 預設關：點完馬上移動游標只是移動，不會變成按著左鍵拖。
    @Test func tapThenSlideOnlyMovesByDefault() {
        let (_, events) = startDrag(tapToDrag: false)
        #expect(!events.contains(.button(.left, down: true)))
        #expect(totalMove(events).dx > 0)
        #expect(!Script().gestures.tapToDrag)
    }

    /// 開著時也只認 0.2 秒內的第二下。
    @Test func aSlowSecondTouchDoesNotStartADrag() {
        let (_, events) = startDrag(pause: 0.25)
        #expect(!events.contains(.button(.left, down: true)))
    }

    @Test func tapThenHoldAndSlideDrags() {
        let (_, events) = startDrag()
        #expect(events.first == .button(.left, down: true))
        #expect(totalMove(events).dx > 0)
    }

    @Test func liftingEndsTheDrag() {
        var (s, _) = startDrag()
        #expect(s.lift() == [.button(.left, down: false)])
    }

    @Test func aSecondFingerDoesNotBreakTheDrag() {
        var (s, _) = startDrag()
        let events = s.touch([(1, 170, 100), (2, 200, 100)])
        #expect(!events.contains(.button(.left, down: false)))
        #expect(totalScroll(events) == (0, 0))
    }

    @Test func aTapTooLongAgoDoesNotStartADrag() {
        var s = Script()
        s.gestures.tapToDrag = true
        _ = s.touch([(1, 100, 100)])
        _ = s.lift(after: 0.06)
        _ = s.touch([(1, 100, 100)], after: 0.8)
        let events = s.slide(from: (100, 100), by: (60, 0))
        #expect(!events.contains(.button(.left, down: true)))
    }

    @Test func aTapFarAwayDoesNotStartADrag() {
        var s = Script()
        s.gestures.tapToDrag = true
        _ = s.touch([(1, 100, 100)])
        _ = s.lift(after: 0.06)
        _ = s.touch([(1, 260, 300)], after: 0.1)
        let events = s.slide(from: (260, 300), by: (60, 0))
        #expect(!events.contains(.button(.left, down: true)))
    }
}

struct TrackpadCancelTests {
    /// 系統把觸控收走（來電、切到背景）：按住的鍵一定要放開，不然 Mac 上的滑鼠一直按著。
    @Test func cancellingReleasesAHeldButton() {
        var s = Script()
        s.gestures.tapToDrag = true
        _ = s.touch([(1, 100, 100)])
        _ = s.lift(after: 0.06)
        _ = s.touch([(1, 100, 100)], after: 0.1)
        _ = s.slide(from: (100, 100), by: (60, 0))
        #expect(s.gestures.cancel() == [.button(.left, down: false)])
    }

    @Test func cancellingEndsAScrollWithoutMomentum() {
        var s = Script()
        _ = s.touch([(1, 100, 100), (2, 140, 100)])
        _ = s.slideTogether([(1, 100, 100), (2, 140, 100)], by: (0, 60))
        #expect(s.gestures.cancel() == [.scrollEnded(vx: 0, vy: 0)])
    }

    @Test func cancellingATapDoesNotClick() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        #expect(s.gestures.cancel().isEmpty)
    }

    @Test func gesturesWorkAgainAfterCancelling() {
        var s = Script()
        _ = s.touch([(1, 100, 100)])
        _ = s.gestures.cancel()
        _ = s.touch([(1, 100, 100)], after: 1)
        #expect(s.lift(after: 0.06) == [.click(.left)])
    }
}

struct TextChangeTests {
    @Test func typingAppends() {
        let change = TextChange(from: "你", to: "你好")
        #expect(change == TextChange(deletions: 0, insertion: "好"))
    }

    @Test func deletingRemovesFromTheEnd() {
        #expect(TextChange(from: "hello", to: "hel") == TextChange(deletions: 2, insertion: ""))
    }

    @Test func autocorrectReplacesTheTail() {
        #expect(TextChange(from: "teh", to: "the ") == TextChange(deletions: 2, insertion: "he "))
    }

    @Test func nothingChanged() {
        #expect(TextChange(from: "abc", to: "abc").isEmpty)
    }

    /// Mac 的 Delete 一次刪一個字，不是一個位元組。
    @Test func emojiCountsAsOneCharacter() {
        #expect(TextChange(from: "a👩‍💻", to: "a") == TextChange(deletions: 1, insertion: ""))
    }

    /// 手機上把游標移到中間修改：Mac 的游標在最後，刪到修改的地方再打回去，結果一樣。
    @Test func editingInTheMiddleRetypesTheRest() {
        #expect(TextChange(from: "hello world", to: "hellox world") == TextChange(deletions: 6, insertion: "x world"))
    }

    @Test func eventsDeleteFirstThenType() {
        let events = TextChange(deletions: 2, insertion: "好").events
        #expect(events == [.key(.delete, []), .key(.delete, []), .text("好")])
    }

    @Test func noEventsWhenNothingChanged() {
        #expect(TextChange(deletions: 0, insertion: "").events.isEmpty)
    }
}
