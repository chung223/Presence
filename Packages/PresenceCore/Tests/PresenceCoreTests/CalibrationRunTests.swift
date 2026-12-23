import Foundation
import Testing
@testable import PresenceCore

struct CalibrationRunTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)
    let phone = UUID()
    let watch = UUID()

    /// 每 0.5 秒檢查一次；`signals` 依「這一段開始後幾秒」回答該台的訊號，每 `every` 秒一筆。回傳結束的時間。
    @discardableResult
    func play(_ run: inout CalibrationRun, from start: Double, until end: Double,
              _ signals: [(device: UUID, every: Double, rssi: (Double) -> Int?)]) -> Double {
        let phase = run.phase
        var t = 0.0
        while start + t <= end, run.phase == phase {
            let now = t0.addingTimeInterval(start + t)
            for s in signals where t.truncatingRemainder(dividingBy: s.every) == 0 {
                if let rssi = s.rssi(t) { run.record(device: s.device, rssi: rssi, at: now) }
            }
            run.tick(at: now)
            t += 0.5
        }
        return start + t
    }

    /// 走到門口（-85）再走回來：10 秒走過去、站到第 20 秒、第 28 秒回到座位（-55）。
    func trip(_ t: Double) -> Int {
        switch t {
        case ..<10: -55 - Int(t * 3)
        case ..<20: -85
        case ..<28: -85 + Int((t - 20) * 3.75)
        default: -55
        }
    }

    @Test("手機一個人走一趟就量完：8 筆收滿就停，走回來自動結束")
    func phoneTrip() throws {
        var run = CalibrationRun(devices: [phone], at: t0)
        let sat = play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 })])
        #expect(run.phase == .readyToWalk)
        #expect(sat <= 9)
        #expect(run.result(for: phone) == nil, "還沒走完")

        run.startWalking(at: t0.addingTimeInterval(20))
        var walkingOut = run, atTheDoor = run
        play(&walkingOut, from: 20, until: 30, [(phone, 1, trip)])
        #expect(walkingOut.canWalkBack(at: t0.addingTimeInterval(30)) == false, "還在往外走，先不叮")
        play(&atTheDoor, from: 20, until: 39, [(phone, 1, trip)])
        #expect(atTheDoor.canWalkBack(at: t0.addingTimeInterval(39)))

        let end = play(&run, from: 20, until: 200, [(phone, 1, trip)])
        #expect(run.phase == .finished)
        #expect(end > 48 && end < 58, "回到座位（第 48 秒）後幾秒內結束，實際 \(end)")
        let result = try #require(run.result(for: phone))
        #expect(result.near == -55)
        #expect(result.far == -85)
        #expect(result.outcome == .thresholds(unlock: -61, lock: -82))
        #expect(result.farMayNotLock == false)
    }

    @Test("手錶 5 秒一筆也能完成；同時沒收到的那台沿用原本")
    func sparseWatchCompletes() throws {
        var run = CalibrationRun(devices: [watch, phone], at: t0)
        let sat = play(&run, from: 0, until: 60, [(watch, 5, { _ in -60 })])
        #expect(run.phase == .readyToWalk)
        #expect(sat >= 40 && sat <= 41, "手機一直沒收到，等到時間到")
        #expect(run.collected(for: phone) == 0)
        run.startWalking(at: t0.addingTimeInterval(50))
        play(&run, from: 50, until: 200, [(watch, 5, { self.trip($0) - 5 })])
        #expect(run.phase == .finished)
        let result = try #require(run.result(for: watch))
        #expect(try #require(result.far) <= -80)
        #expect(run.result(for: phone)?.outcome == .notHeard)
    }

    @Test("走路時被身體擋住 2 秒的低點不影響遠處值")
    func briefBlockIsIgnored() throws {
        var run = CalibrationRun(devices: [phone], at: t0)
        play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 })])
        run.startWalking(at: t0)
        play(&run, from: 0, until: 200, [(phone, 1, { (1...2).contains($0) || (13...14).contains($0) ? -99 : self.trip($0) })])
        #expect(run.result(for: phone)?.far == -85)
    }

    @Test("沒走遠就不套用：等到時間到，回報差不多")
    func stayingPutIsTooSimilar() {
        var run = CalibrationRun(devices: [phone], at: t0)
        play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 })])
        run.startWalking(at: t0)
        let end = play(&run, from: 0, until: 200, [(phone, 1, { $0 > 5 && $0 < 15 ? -61 : -55 })])
        #expect(end >= 90)
        #expect(run.result(for: phone)?.outcome == .tooSimilar)
    }

    @Test("走到門口就收不到、走回來才又收到：算得出遠處，也會叮一聲，不會說兩個地方差不多")
    func signalLostAtTheDoor() throws {
        // 走 6 秒就斷，安靜到第 25 秒走回來
        let lost: (Double) -> Int? = { $0 < 6 ? -55 - Int($0 * 4) : $0 < 25 ? nil : -55 }
        var run = CalibrationRun(devices: [phone], at: t0)
        play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 })])
        run.startWalking(at: t0)
        var atTheDoor = run
        play(&atTheDoor, from: 0, until: 14, [(phone, 1, lost)])
        #expect(atTheDoor.canWalkBack(at: t0.addingTimeInterval(14)) == false, "可能只是漏了幾筆")
        play(&run, from: 0, until: 20, [(phone, 1, lost)])
        #expect(run.canWalkBack(at: t0.addingTimeInterval(20)))
        run.record(device: phone, rssi: -55, at: t0.addingTimeInterval(25))
        play(&run, from: 26, until: 200, [(phone, 1, { _ in -55 })])
        #expect(run.phase == .finished)
        let result = try #require(run.result(for: phone))
        #expect(result.far == -75, "斷掉前最弱的一筆")
        #expect(result.outcome == .thresholds(unlock: -59, lock: -72))
    }

    @Test("坐在位子上漏訊號幾秒，或手錶本來就很久才一筆，都不當成走遠了")
    func shortGapsAreNotTheDoor() {
        var run = CalibrationRun(devices: [phone, watch], at: t0)
        play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 }), (watch, 5, { _ in -60 })])
        #expect(run.phase == .readyToWalk)
        run.startWalking(at: t0)
        let end = play(&run, from: 0, until: 200, [
            (phone, 1, { $0 > 5 && $0 < 13 ? nil : -55 }),
            (watch, 1, { $0 == 1 || $0 >= 14 && Int($0).isMultiple(of: 5) ? -60 : nil }),
        ])
        #expect(end >= 90)
        #expect(run.result(for: phone)?.outcome == .tooSimilar)
        #expect(run.result(for: watch)?.outcome == .tooSimilar)
    }

    @Test("整趟完全收不到訊號，遠處當作 -95；鎖定門檻不會低到幾乎不鎖")
    func silentTrip() {
        var run = CalibrationRun(devices: [phone], at: t0)
        play(&run, from: 0, until: 60, [(phone, 1, { _ in -55 })])
        run.startWalking(at: t0)
        play(&run, from: 0, until: 200, [])
        #expect(run.result(for: phone)?.far == -95)
        #expect(run.result(for: phone)?.outcome == .thresholds(unlock: -61, lock: -86))
    }

    @Test("座位上什麼都沒收到：直接結束，不用走這一趟")
    func nothingHeardEndsEarly() {
        var run = CalibrationRun(devices: [phone], at: t0)
        play(&run, from: 0, until: 60, [])
        #expect(run.phase == .finished)
        #expect(run.result(for: phone)?.outcome == .notHeard)
    }

    @Test("解鎖門檻比座位低 3 到 6：遠近差越多放寬越多；單筆低點不會把它拉到很遠")
    func thresholdFormula() {
        #expect(CalibrationRun.outcome(near: [-55, -55, -55, -55, -55, -55, -63, -64], far: -85) == .thresholds(unlock: -61, lock: -82))
        #expect(CalibrationRun.outcome(near: [-60, -61, -85], far: -86) == .thresholds(unlock: -66, lock: -83))
        // 門口只弱 10 dB：不放寬太多，鎖定門檻也要跟解鎖拉開 5 dB
        #expect(CalibrationRun.outcome(near: Array(repeating: -55, count: 8), far: -65) == .thresholds(unlock: -58, lock: -63))
        #expect(CalibrationRun.outcome(near: Array(repeating: -55, count: 8), far: -62) == .tooSimilar)
    }
}
