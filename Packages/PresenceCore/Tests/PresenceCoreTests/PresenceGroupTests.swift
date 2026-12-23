import Foundation
import Testing
@testable import PresenceCore

private extension Presence {
    var isAway: Bool { if case .away = self { true } else { false } }
}

struct PresenceGroupTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)
    let phone = UUID()
    let watch = UUID()
    let phoneSettings = ProximitySettings(unlockRSSI: -50, lockRSSI: -70, lockDelay: 5, signalTimeout: 60)
    let watchSettings = ProximitySettings(unlockRSSI: -62, lockRSSI: -80, lockDelay: 5, signalTimeout: 60)

    func makeGroup() -> PresenceGroup {
        PresenceGroup(devices: [phone: phoneSettings, watch: watchSettings], now: t0)
    }

    /// 兩台裝置交錯送樣本，每 0.5 秒一輪。
    @discardableResult
    func feed(_ group: inout PresenceGroup, phone p: Int?, watch w: Int?, seconds: Double, from start: Double) -> [PresenceChange] {
        var changes: [PresenceChange] = []
        var t = start
        while t < start + seconds {
            let date = t0.addingTimeInterval(t)
            if let p, let c = group.record(device: phone, rssi: p, at: date) { changes.append(c) }
            if let w, let c = group.record(device: watch, rssi: w, at: date) { changes.append(c) }
            if let c = group.tick(at: date) { changes.append(c) }
            t += 0.5
        }
        return changes
    }

    @Test func anyDeviceNearMeansNear() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -60, seconds: 10, from: 0)
        #expect(group.presence == .near)
    }

    @Test("手錶訊號變弱但手機還在，不會鎖定")
    func doesNotDepartWhileAnotherDeviceIsNear() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 3, from: 0)
        let changes = feed(&group, phone: -45, watch: -95, seconds: 20, from: 3)
        #expect(changes.contains { if case .departed = $0 { true } else { false } } == false)
        #expect(group.presence == .near)
    }

    @Test func departsOnceWhenAllDevicesAreAway() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 3, from: 0)
        let changes = feed(&group, phone: -90, watch: -95, seconds: 20, from: 3)
        #expect(changes == [.departed(.weakSignal)])
    }

    @Test("每台裝置用自己的門檻：-60 對手錶夠近，對手機不夠")
    func eachDeviceUsesItsOwnThresholds() throws {
        var group = makeGroup()
        feed(&group, phone: -60, watch: nil, seconds: 3, from: 0)
        #expect(group.canUnlock == false)
        feed(&group, phone: -60, watch: -60, seconds: 3, from: 3)
        #expect(group.canUnlock)
        let watchEngine = try #require(group.engine(for: watch))
        #expect(watchEngine.canUnlock)
    }

    @Test func arrivalFromEitherDevice() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -95, seconds: 20, from: 0)
        let changes = feed(&group, phone: -90, watch: -55, seconds: 3, from: 20)
        #expect(changes.contains(.arrived))
    }

    @Test("新加入的裝置從未知開始，不會讓已離開的狀態直接算回來")
    func newDeviceStartsUnknown() {
        var group = PresenceGroup(devices: [phone: phoneSettings], now: t0)
        feed(&group, phone: -90, watch: nil, seconds: 20, from: 0)
        group.configure([phone: phoneSettings, watch: watchSettings], now: t0.addingTimeInterval(20))
        #expect(group.presence == .unknown)
        #expect(group.canUnlock == false)
    }

    @Test func removingADeviceUpdatesThePresence() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -55, seconds: 10, from: 0)
        #expect(group.presence == .near)
        group.configure([phone: phoneSettings], now: t0.addingTimeInterval(10))
        guard case .away = group.presence else {
            Issue.record("只剩手機，而手機已離開，應該是 away，實際是 \(group.presence)")
            return
        }
    }

    @Test("移除在附近的那台後，剩下的都已離開，要回報離開")
    func removingTheNearDeviceReportsDeparture() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -55, seconds: 20, from: 0)
        #expect(group.presence == .near)
        group.configure([phone: phoneSettings], now: t0.addingTimeInterval(20))
        #expect(group.tick(at: t0.addingTimeInterval(21)) == .departed(.weakSignal))
        #expect(group.tick(at: t0.addingTimeInterval(22)) == nil, "只回報一次")
    }

    @Test("手機一直在附近時，手錶訊號抖動不會觸發「走回來」")
    func jitteryDeviceDoesNotTriggerArrivalWhileGroupIsNear() {
        var group = makeGroup()
        var changes = feed(&group, phone: -45, watch: -55, seconds: 3, from: 0)
        #expect(changes.filter { $0 == .arrived }.count == 1)
        for i in 0..<10 {
            let watch = i.isMultiple(of: 2) ? -85 : -55
            changes = feed(&group, phone: -45, watch: watch, seconds: 6, from: 3 + Double(i) * 6)
            #expect(changes.contains(.arrived) == false)
        }
    }

    @Test("全部都要在附近：任一台離開就鎖")
    func allNearPolicyDepartsWhenAnyDeviceLeaves() {
        var group = makeGroup()
        group.policy = .allNear
        feed(&group, phone: -45, watch: -55, seconds: 3, from: 0)
        #expect(group.presence == .near)
        let changes = feed(&group, phone: -45, watch: -95, seconds: 20, from: 3)
        #expect(changes == [.departed(.weakSignal)])
    }

    @Test("全部都要在附近：每一台都夠近才能解鎖")
    func allNearPolicyNeedsEveryDeviceToUnlock() {
        var group = makeGroup()
        group.policy = .allNear
        feed(&group, phone: -45, watch: -95, seconds: 20, from: 0)
        #expect(group.canUnlock == false)
        let changes = feed(&group, phone: -45, watch: -55, seconds: 3, from: 20)
        #expect(group.canUnlock)
        #expect(changes.contains(.arrived))
    }

    @Test("帶著兩台走開：手機變弱離開、手錶只是安靜，30 秒內就算離開，而且只回報一次")
    func silentWatchLeavesWithThePhone() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 5, from: 0)
        let changes = feed(&group, phone: -90, watch: nil, seconds: 30, from: 5)
        #expect(changes == [.departed(.weakSignal)])
        // 手錶自己也逾時、手機離開已久，都不會再變回在附近
        #expect(feed(&group, phone: -90, watch: nil, seconds: 200, from: 35).isEmpty)
        #expect(group.presence.isAway)
        #expect(group.presence(of: watch)?.isAway == true)
    }

    @Test("手錶還沒收到足夠訊號就跟著手機走了，也要能離開")
    func unknownWatchLeavesWithThePhone() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: nil, seconds: 5, from: 0)
        #expect(feed(&group, phone: -90, watch: nil, seconds: 25, from: 5) == [.departed(.weakSignal)])
    }

    @Test("跟著算離開之後，弱訊號不會讓它重來，強訊號才算回來")
    func followerReturnsOnStrongSignalOnly() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 5, from: 0)
        feed(&group, phone: -90, watch: nil, seconds: 30, from: 5)
        #expect(group.record(device: watch, rssi: -90, at: t0.addingTimeInterval(36)) == nil)
        #expect(group.presence.isAway)
        group.record(device: watch, rssi: -60, at: t0.addingTimeInterval(41))
        #expect(group.presence == .near)
    }

    @Test("手機早就離開、手錶在座位上安靜 25 秒，不算離開")
    func quietWatchStaysWhenPhoneLeftLongAgo() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 5, from: 0)
        feed(&group, phone: -90, watch: -60, seconds: 300, from: 5)
        #expect(feed(&group, phone: -90, watch: nil, seconds: 25, from: 305).isEmpty)
        #expect(group.presence == .near)
    }

    @Test("手機本來就放在別的房間：Mac 剛醒來時手錶安靜一下，不算一起走")
    func phoneThatWasNeverNearDoesNotTakeTheWatchAlong() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -60, seconds: 5, from: 0)
        #expect(feed(&group, phone: -90, watch: nil, seconds: 25, from: 5).isEmpty)
        #expect(group.presence == .near)
    }

    @Test("複查人還在不在：照策略合併")
    func stillHereFollowsThePolicy() {
        var group = makeGroup()
        feed(&group, phone: -90, watch: -55, seconds: 5, from: 0)
        let later = t0.addingTimeInterval(10)
        group.tick(at: later)
        #expect(group.canUnlock == false)
        #expect(group.stillHere(at: later))
        group.policy = .allNear
        #expect(group.stillHere(at: later) == false)
        #expect(PresenceGroup(now: t0).stillHere(at: t0) == false)
    }

    @Test("訊號在門檻上下跳（人在隔壁房）：剛走回來那幾秒照舊，之後的複查要最近一段時間都夠強")
    func laterChecksNeedASteadySignal() {
        var group = PresenceGroup(devices: [phone: phoneSettings], now: t0)
        for second in 0..<20 { group.record(device: phone, rssi: -90, at: t0.addingTimeInterval(Double(second))) }
        var arrived: Double?
        for (i, rssi) in [-48, -48, -48, -60, -60, -48, -48].enumerated() {
            let t = 20 + Double(i)
            if group.record(device: phone, rssi: rssi, at: t0.addingTimeInterval(t)) == .arrived { arrived = t }
        }
        #expect(arrived == 22)
        #expect(group.stillHere(at: t0.addingTimeInterval(26)))
        #expect(group.stillHere(at: t0.addingTimeInterval(27)) == false)

        // 真的坐下來的人，再幾秒就過得了
        feed(&group, phone: -48, watch: nil, seconds: 7, from: 27)
        #expect(group.stillHere(at: t0.addingTimeInterval(34)))
    }

    @Test("兩台都只是安靜：不提早算離開，等到逾時才回報一次")
    func bothSilentWaitsForTheTimeout() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 5, from: 0)
        #expect(feed(&group, phone: nil, watch: nil, seconds: 55, from: 5).isEmpty)
        #expect(group.presence == .near)
        #expect(feed(&group, phone: nil, watch: nil, seconds: 60, from: 60) == [.departed(.signalLost)])
    }

    @Test("放寬門檻只給剛才一起離開的裝置，早就放在別的房間的手機不算")
    func weakReadingsSkipDevicesThatLeftLongAgo() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -60, seconds: 5, from: 0)
        feed(&group, phone: -90, watch: -60, seconds: 300, from: 5)
        #expect(group.weakReadings.isEmpty, "整組還沒離開")
        feed(&group, phone: -90, watch: -85, seconds: 15, from: 305)
        #expect(group.weakReadings == [watch: -85])

        var together = makeGroup()
        feed(&together, phone: -45, watch: -60, seconds: 5, from: 0)
        feed(&together, phone: -90, watch: -85, seconds: 15, from: 5)
        #expect(together.weakReadings == [phone: -90, watch: -85])
    }

    @Test("倒數到 0 還在等下一筆時，畫面分得出是「確認中」")
    func countdownTellsConfirmingApart() {
        var group = PresenceGroup(devices: [watch: watchSettings], now: t0)
        for i in 0..<5 { group.record(device: watch, rssi: -60, at: t0.addingTimeInterval(Double(i) * 6)) }
        group.record(device: watch, rssi: -90, at: t0.addingTimeInterval(30))
        #expect(group.departureCountdown(at: t0.addingTimeInterval(32)) == .remaining(3))
        group.tick(at: t0.addingTimeInterval(37))
        #expect(group.departureCountdown(at: t0.addingTimeInterval(37)) == .confirming)
    }

    @Test func emptyGroupIsUnknownAndCannotUnlock() {
        let group = PresenceGroup(now: t0)
        #expect(group.presence == .unknown)
        #expect(group.canUnlock == false)
    }

    @Test func resetMakesEveryDeviceUnknown() {
        var group = makeGroup()
        feed(&group, phone: -45, watch: -55, seconds: 3, from: 0)
        group.reset(at: t0.addingTimeInterval(3))
        #expect(group.presence == .unknown)
        #expect(group.canUnlock == false)
    }
}
