import Foundation
import Testing
@testable import PresenceCore

struct ProximityScaleTests {
    let scale = ProximityScale(unlockRSSI: -60, lockRSSI: -75)

    @Test("段落的界線跟會不會鎖、會不會解一致")
    func zonesMatchTheThresholds() {
        #expect(scale.zone(of: -60) == .near)
        #expect(scale.zone(of: -61) == .middle)
        #expect(scale.zone(of: -75) == .middle)
        #expect(scale.zone(of: -76) == .away)
        #expect(scale.zone(of: nil) == .away)
        // 同樣的訊號，門檻不同的那台還在旁邊
        #expect(ProximityScale(unlockRSSI: -70, lockRSSI: -80).zone(of: -65) == .near)
    }

    @Test("越弱越右，落在自己那一段裡，只有沒訊號才到最右端")
    func positionsAreMonotonicAndInsideTheZone() {
        let positions = (20...110).map { scale.position(of: -$0) }
        #expect(positions == positions.sorted())
        #expect(positions.first == 0)
        #expect(scale.position(of: -60) == 0.42)
        #expect(scale.position(of: -61) > 0.42 && scale.position(of: -75) <= 0.66 + 1e-9)
        #expect(scale.position(of: -76) > 0.66 && scale.position(of: -110) < 1)
        #expect(scale.position(of: nil) == 1)
        // 兩個門檻一樣時沒有中間段，不能除以 0
        #expect(ProximityScale(unlockRSSI: -60, lockRSSI: -60).position(of: -61).isFinite)
    }

    @Test("小幅跳動不移動；換段、差 5 dB、或安靜夠久才動")
    func markerIgnoresJitter() {
        var marker = ProximityMarker()
        func update(_ rssi: Int?, silentFor: TimeInterval = 0) -> Int? {
            marker.update(rssi: rssi, silentFor: silentFor, scale: scale)
            return marker.rssi
        }
        #expect(update(-50) == -50)
        #expect(update(-54) == -50)
        #expect(update(-55) == -55)
        #expect(update(-58) == -55)
        #expect(update(-61) == -61, "換到中間那一段")
        #expect(update(nil, silentFor: 8) == -61, "手錶平常就這麼久才一筆")
        #expect(update(nil, silentFor: 20) == nil)
    }

    @Test("重疊的圖示往兩邊錯開，順序不變、不超出兩端")
    func overlappingIconsSpread() {
        func spread(_ p: [Double], width: Double = 400) -> [Double] {
            ProximityScale.spread(p, width: width, spacing: 44, inset: 20)
        }
        #expect(spread([0.2, 0.8]) == [80, 320], "夠遠就不動")
        #expect(spread([0.5, 0.5]) == [178, 222])
        #expect(spread([0.52, 0.5]) == [226, 182], "順序跟著傳入的，不是左右")
        #expect(spread([1, 1]) == [336, 380])
        #expect(spread([0, 0.01, 1]) == [20, 64, 380])
        #expect(spread([0.5, 0.5, 0.5], width: 100) == [20, 50, 80], "放不下就平均分配")
    }
}

struct LockCorrectionTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)
    let phone = UUID()
    let watch = UUID()

    @Test("鎖錯了：只調低訊號弱的那台的鎖定門檻，附上原本的值可以復原")
    func suggestsLowerLockThreshold() {
        var correction = LockCorrection()
        correction.didLock(reason: .weakSignal, readings: [phone: -78], at: t0)
        let suggestion = correction.didUnlock(manually: true, lockThresholds: [phone: -75, watch: -80], signalTimeout: 60, at: t0.addingTimeInterval(20))
        #expect(suggestion == .lockThresholds([phone: .init(before: -75, after: -82)]))
    }

    @Test("連按很多次也不會低於 -92；已經更低的不會被調高")
    func neverBelowTheFloor() {
        var threshold = -75
        for day in 0..<10 {
            var correction = LockCorrection()
            let now = t0.addingTimeInterval(Double(day) * 86400)
            correction.didLock(reason: .weakSignal, readings: [phone: -90], at: now)
            if case .lockThresholds(let changes) = correction.didUnlock(manually: true, lockThresholds: [phone: threshold], signalTimeout: 60, at: now),
               let change = changes[phone] { threshold = change.after }
        }
        #expect(threshold == -92)
        var correction = LockCorrection()
        correction.didLock(reason: .weakSignal, readings: [phone: -97], at: t0)
        #expect(correction.didUnlock(manually: true, lockThresholds: [phone: -95], signalTimeout: 60, at: t0) == nil)
    }

    @Test("收不到訊號鎖的，建議換下一檔；最長那檔就不問")
    func suggestsLongerTimeout() {
        for (now, next) in [(60, 120), (45, 60), (600, nil)] as [(Double, Double?)] {
            var correction = LockCorrection()
            correction.didLock(reason: .signalLost, readings: [:], at: t0)
            #expect(correction.didUnlock(manually: true, lockThresholds: [phone: -75], signalTimeout: now, at: t0.addingTimeInterval(3))
                    == next.map { .signalTimeout(.init(before: now, after: $0)) })
        }
    }

    @Test("過了 20 秒、自動解開、自己鎖的、同一天問過了，都不問")
    func staysQuietOtherwise() {
        func ask(_ correction: inout LockCorrection, manually: Bool = true, after: Double = 5, at start: Date) -> Bool {
            correction.didUnlock(manually: manually, lockThresholds: [phone: -75], signalTimeout: 60, at: start.addingTimeInterval(after)) != nil
        }
        var correction = LockCorrection()
        let lock = { (c: inout LockCorrection, at: Date) in c.didLock(reason: .weakSignal, readings: [self.phone: -80], at: at) }
        #expect(ask(&correction, at: t0) == false)
        lock(&correction, t0)
        #expect(ask(&correction, after: 21, at: t0) == false)
        lock(&correction, t0)
        #expect(ask(&correction, manually: false, at: t0) == false)
        lock(&correction, t0)
        correction.didLockManually()
        #expect(ask(&correction, at: t0) == false)
        lock(&correction, t0)
        #expect(ask(&correction, at: t0))
        lock(&correction, t0.addingTimeInterval(60))
        #expect(ask(&correction, at: t0.addingTimeInterval(60)) == false)
    }
}

struct LockConfirmationTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    /// 每 0.1 秒問一次，回傳發生的動作與時間。
    func run(_ method: LockConfirmation.Method, seconds: Double = 8, locked: (Double) -> Bool?) -> [(at: Double, action: LockConfirmation.Action)] {
        var confirmation = LockConfirmation(method: method, sentAt: t0)
        return (0...Int(seconds * 10)).compactMap { tenth in
            let t = Double(tenth) / 10
            let action = confirmation.poll(locked: locked(t), at: t0.addingTimeInterval(t))
            return action == .none ? nil : (t, action)
        }
    }

    @Test func reportsOnceWhenLocked() {
        let events = run(.lockScreen) { $0 >= 0.2 }
        #expect(events.map(\.action) == [.reportLocked])
        #expect(events.first?.at == 0.2)
    }

    @Test("都沒鎖上：1.5 秒重送一次、3 秒回報失敗，不說已鎖定")
    func resendsOnceThenFails() {
        let events = run(.lockScreen) { _ in false }
        #expect(events.map(\.action) == [.lockAgain, .reportFailure])
        #expect(events.map(\.at) == [1.5, 3])
        #expect(run(.lockScreen) { $0 >= 1.7 }.map(\.action) == [.lockAgain, .reportLocked])
    }

    @Test("說了失敗之後才鎖上，仍要更正一次")
    func lateLockIsStillReported() {
        #expect(run(.lockScreen) { $0 >= 5 }.map(\.action) == [.lockAgain, .reportFailure, .reportLocked])
    }

    @Test("螢幕保護程式模式 3 秒內鎖上就不重送")
    func screensaverGetsMoreTime() {
        #expect(run(.screensaver) { $0 >= 2.8 }.map(\.action) == [.reportLocked])
        #expect(run(.screensaver) { _ in false }.map(\.at) == [3, 4.5])
    }

    @Test("查不到狀態時不說失敗")
    func unknownIsNotFailure() {
        #expect(run(.lockScreen) { _ in nil }.map(\.action) == [.lockAgain])
    }
}

struct WelcomeBackTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    func context(_ change: (inout WelcomeBack.Context) -> Void = { _ in }) -> WelcomeBack? {
        var c = WelcomeBack.Context()
        c.absence = 23 * 60
        c.unlockedOnReturn = true
        c.isUnlocked = true
        change(&c)
        return WelcomeBack.decide(c)
    }

    @Test func showsAbsenceOnlyWhenEverythingFits() {
        #expect(context() == .away(23 * 60))
        #expect(context { $0.absence = 299 } == nil)
        #expect(context { $0.absence = nil } == nil)
        #expect(context { $0.unlockedOnReturn = false } == nil)
        #expect(context { $0.isUnlocked = false } == nil)
        #expect(context { $0.isSharingScreen = true; $0.someoneUnlockedWhileAway = true } == nil)
    }

    @Test("有事才換句，一次一件，有人解鎖過最優先")
    func oneThingAtATime() {
        #expect(context { $0.someoneUnlockedWhileAway = true; $0.battery = 5; $0.onACPower = false; $0.phoneMissing = true } == .someoneUnlocked)
        #expect(context { $0.battery = 12; $0.onACPower = false; $0.phoneMissing = true } == .lowBattery(12))
        #expect(context { $0.battery = 12; $0.onACPower = true } == .away(23 * 60))
        #expect(context { $0.phoneMissing = true } == .phoneNotConnected)
    }

    @Test("離開多久算到走回來為止；中間路過一下仍算同一次；早就回來了就不算")
    func absenceDuration() {
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        var absence = Absence()
        absence.observe(.near, at: at(0))
        #expect(absence.duration(at: at(1)) == nil)
        absence.observe(.away(.weakSignal, since: at(10)), at: at(11))
        absence.observe(.near, at: at(300))
        absence.observe(.leaving(since: at(310)), at: at(310))
        absence.observe(.away(.weakSignal, since: at(320)), at: at(320))
        absence.observe(.near, at: at(610))
        #expect(absence.duration(at: at(615)) == 600)
        #expect(absence.duration(at: at(1000)) == nil)
        // 回來坐了很久之後又離開，是新的一次
        absence.observe(.away(.weakSignal, since: at(1000)), at: at(1000))
        #expect(absence.duration(at: at(1400)) == 400)
    }
}

struct PausedAwayReminderTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    @Test("手動暫停中離開、閒置滿 60 秒才提醒，每次暫停一次，人回來就收掉")
    func remindsOncePerPause() {
        var reminder = PausedAwayReminder()
        let away = Presence.away(.weakSignal, since: t0)
        func update(_ until: Date?, _ presence: Presence, idle: TimeInterval = 90, locked: Bool = false, after: Double = 100) -> Bool {
            reminder.update(manualPauseUntil: until, presence: presence, idle: idle, screenLocked: locked, at: t0.addingTimeInterval(after))
        }
        let first = t0.addingTimeInterval(3600), second = t0.addingTimeInterval(7200)
        #expect(update(nil, away) == false, "信任的網路、簡報的暫停不提醒")
        #expect(update(first, away, idle: 59) == false)
        #expect(update(first, away))
        #expect(update(first, away, idle: 0), "提醒中，不因為有人碰了就收掉")
        #expect(update(first, .near) == false)
        #expect(update(first, away) == false, "同一次暫停不再提醒")
        #expect(update(second, away))
        #expect(update(second, away, locked: true) == false)
        #expect(PausedAwayReminder().isActive == false)
        var expired = PausedAwayReminder()
        #expect(expired.update(manualPauseUntil: first, presence: away, idle: 90, screenLocked: false, at: first) == false)
    }
}
