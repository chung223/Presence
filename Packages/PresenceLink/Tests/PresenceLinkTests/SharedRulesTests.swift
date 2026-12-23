import Foundation
import SwiftUI
import Testing
@testable import PresenceLink
#if os(macOS)
import AppKit
#endif

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func makeStatus(_ presence: MacPresence = .near, locked: Bool = false, pausedUntil: Date? = nil,
                        event: LinkEvent? = nil, sentAt: Date = now, change: (inout LinkStatus) -> Void = { _ in }) -> LinkStatus {
    var status = LinkStatus(macName: "Mac", presence: presence, summary: "Mac 組的字", locked: locked,
                            pausedUntil: pausedUntil, event: event, sentAt: sentAt)
    change(&status)
    return status
}

// MARK: - 顏色

struct PaletteTests {
    typealias RGB = (r: Double, g: Double, b: Double)

    static let texts: [Palette.Swatch] = [Palette.Code.accent, Palette.Code.near, Palette.Code.leaving,
                                          Palette.Code.warn, Palette.Code.error, Palette.Code.paused]

    static func rgb(_ code: UInt32) -> RGB {
        (Double(code >> 16 & 0xFF) / 255, Double(code >> 8 & 0xFF) / 255, Double(code & 0xFF) / 255)
    }

    static func mix(_ top: RGB, _ opacity: Double, over base: RGB) -> RGB {
        func f(_ a: Double, _ b: Double) -> Double { a * opacity + b * (1 - opacity) }
        return (f(top.r, base.r), f(top.g, base.g), f(top.b, base.b))
    }

    /// WCAG 的對比公式。
    static func contrast(_ a: RGB, _ b: RGB) -> Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        func luminance(_ c: RGB) -> Double { 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b) }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    @Test("狀態色：當文字放在卡片與底色上至少 4.5，當圖示放在自己的圓底上至少 3", arguments: texts)
    func statusColorsAreReadable(swatch: Palette.Swatch) {
        for (tint, card, background, opacity) in [
            (swatch.light, Palette.Code.card.light, Palette.Code.background.light, Palette.glyphOpacityLight),
            (swatch.dark, Palette.Code.card.dark, Palette.Code.background.dark, Palette.glyphOpacityDark),
        ] {
            let tint = Self.rgb(tint), card = Self.rgb(card)
            #expect(Self.contrast(tint, card) >= 4.5)
            #expect(Self.contrast(tint, Self.rgb(background)) >= 4.5)
            #expect(Self.contrast(tint, Self.mix(tint, opacity, over: card)) >= 3)
        }
    }

    @Test("按鈕：陶土配白字（字在下緣）、簡報按鈕配黑字、Mac 側邊欄選取配白字")
    func buttonTextIsReadable() {
        let white = Self.rgb(0xFFFFFF), black = Self.rgb(0)
        for code in [Palette.Code.clayBottom.light, Palette.Code.clayBottom.dark] {
            #expect(Self.contrast(white, Self.rgb(code)) >= 4.5)
        }
        for code in [Palette.Code.clayTop.light, Palette.Code.clayTop.dark] {
            #expect(Self.contrast(white, Self.rgb(code)) >= 3)
        }
        for code in [Palette.Code.stageTop.dark, Palette.Code.stageBottom.dark] {
            #expect(Self.contrast(black, Self.rgb(code)) >= 4.5)
        }
        #expect(Self.contrast(white, Self.rgb(Palette.Code.macAccent.light)) >= 4.5)
        // 選取的那一列是粗一點的字，系統自己的藍色也只有 4 左右
        #expect(Self.contrast(white, Self.rgb(Palette.Code.macAccent.dark)) >= 4)
    }

    @Test("增加對比時，卡片邊框看得出來")
    func increasedBorderIsVisible() {
        for (ink, card) in [(0x000000, Palette.Code.card.light), (0xFFFFFF, Palette.Code.card.dark)] as [(UInt32, UInt32)] {
            let border = Self.mix(Self.rgb(ink), Palette.borderOpacityIncreased, over: Self.rgb(card))
            #expect(Self.contrast(border, Self.rgb(card)) >= 3)
        }
    }

    #if os(macOS)
    @Test("淺色、深色沒有接反")
    func swatchFollowsAppearance() throws {
        for (name, code) in [(NSAppearance.Name.aqua, Palette.Code.near.light), (.darkAqua, Palette.Code.near.dark),
                             (.accessibilityHighContrastDarkAqua, Palette.Code.near.dark)] {
            var red: Double?
            try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                red = NSColor(Palette.near).usingColorSpace(.sRGB).map { Double($0.redComponent) }
            }
            #expect(abs(try #require(red) - Self.rgb(code).r) < 0.01)
        }
    }
    #endif
}

// MARK: - 狀態新不新

struct StatusFreshnessTests {
    let updated = now.addingTimeInterval(-600)

    func evaluate(_ state: LinkCentral.State, saved: Bool = false, lostFor: TimeInterval) -> StatusFreshness {
        .evaluate(.init(status: makeStatus(), updatedAt: updated, isSaved: saved), state: state,
                  lostAt: now.addingTimeInterval(-lostFor), now: now)
    }

    @Test("斷 2 秒仍是即時的，斷 4 秒變成上次的")
    func briefDropStaysLive() {
        #expect(evaluate(.connecting, lostFor: 2) == .live)
        #expect(evaluate(.connecting, lostFor: 4) == .lastKnown(updated))
        #expect(StatusFreshness.graceEnds(lostAt: now.addingTimeInterval(-2), now: now) == now.addingTimeInterval(1))
        #expect(StatusFreshness.graceEnds(lostAt: now.addingTimeInterval(-4), now: now) == nil)
    }

    @Test("剛打開 App（才開始連）：第一格就說這是上次的，不等 3 秒")
    func coldStartIsLastKnown() {
        #expect(evaluate(.connecting, saved: true, lostFor: 0) == .lastKnown(updated))
        #expect(StatusFreshness.evaluate(.init(status: nil, updatedAt: nil, isSaved: false), state: .connecting, lostAt: now, now: now) == .none)
    }

    @Test("藍牙關著不會自己連回來，不用等")
    func bluetoothOffSkipsGrace() {
        #expect(evaluate(.bluetoothOff, lostFor: 0) == .lastKnown(updated))
    }
}

// MARK: - 存檔與小工具

struct SharedStatusRulesTests {
    let pairing = PairingInfo.generate(macName: "Mac")
    let earlier = now.addingTimeInterval(-600)

    func saved(_ status: LinkStatus, pairingID: UUID?, updatedAt: Date? = nil) -> SharedStatus {
        SharedStatus(macName: "Mac", status: status, connected: true, updatedAt: updatedAt ?? earlier, pairingID: pairingID)
    }

    func store(live: LinkStatus? = nil, connected: Bool = false, saved: SharedStatus?, pairing: PairingInfo?) -> SharedStatus {
        .toStore(live: live, liveUpdatedAt: live == nil ? nil : now, connected: connected, saved: saved, pairing: pairing, now: now)
    }

    func show(live: LinkStatus? = nil, saved: SharedStatus?, pairing: PairingInfo?) -> SharedStatus.Shown {
        SharedStatus.toShow(live: live, liveUpdatedAt: live == nil ? nil : now, saved: saved, pairing: pairing, now: now)
    }

    @Test("剛打開 App 還沒連上：沿用上次的狀態與時間，只把連著改成 false")
    func startupKeepsSavedStatus() {
        let old = saved(makeStatus(locked: true), pairingID: pairing.id)
        let stored = store(saved: old, pairing: pairing)
        #expect(stored.status == old.status)
        #expect(stored.updatedAt == earlier)
        #expect(stored.connected == false)
        let shown = show(saved: old, pairing: pairing)
        #expect(shown.status?.locked == true)
        #expect(shown.updatedAt == earlier)
        #expect(shown.isSaved)
    }

    @Test("換配對到同名的另一台 Mac、取消配對：舊狀態不再出現")
    func savedStatusBelongsToOnePairing() {
        let old = saved(makeStatus(), pairingID: UUID())
        #expect(store(saved: old, pairing: pairing).status == nil)
        #expect(show(saved: old, pairing: pairing).status == nil)
        let mine = saved(makeStatus(), pairingID: pairing.id)
        #expect(store(live: makeStatus(), saved: mine, pairing: nil) == SharedStatus(macName: nil, status: nil, connected: false, updatedAt: now))
        #expect(show(saved: mine, pairing: nil).status == nil)
    }

    @Test("舊版存的沒有配對編號：解得開，名稱相同就能用")
    func oldFileWithoutPairingID() throws {
        let data = try WatchMessage.encode(saved(makeStatus(), pairingID: pairing.id))
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["pairingID"] = nil
        let old = try WatchMessage.decode(SharedStatus.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.pairingID == nil)
        #expect(store(saved: old, pairing: pairing).status != nil)
        #expect(store(saved: old, pairing: PairingInfo.generate(macName: "另一台")).status == nil)
    }

    @Test("這次收到的狀態優先；告別那則精簡過的不蓋掉完整的；事件不存")
    func liveStatusWins() {
        let old = saved(makeStatus(), pairingID: pairing.id)
        let live = makeStatus(.away, locked: true, event: .lockedAway) { $0.notice = LinkNotice.lockFailed.rawValue }
        let stored = store(live: live, connected: true, saved: old, pairing: pairing)
        #expect(stored.status?.locked == true && stored.connected && stored.updatedAt == now)
        #expect(stored.status?.event == nil && stored.status?.notice == nil)
        #expect(show(live: live, saved: old, pairing: pairing) == .init(status: live, updatedAt: now, isSaved: false))
        let goodbye = makeStatus(.waiting) { $0.farewell = LinkFarewell.restarting.rawValue }
        #expect(store(live: goodbye, saved: old, pairing: pairing).status == old.status)
    }

    @Test("上次存的：暫停已經到點就不再說暫停中；昨天的不顯示今天在座多久")
    func savedStatusIsAdjustedToNow() throws {
        let until = now.addingTimeInterval(-60)
        let paused = makeStatus(.paused, pausedUntil: until) { $0.mac = MacInfo(battery: 50, deskSecondsToday: 3600) }
        let shown = show(saved: saved(paused, pairingID: pairing.id), pairing: pairing)
        #expect(shown.status?.pausedUntil == nil && shown.status?.presence == .waiting)
        #expect(shown.updatedAt == until)
        #expect(shown.status?.mac?.deskSecondsToday == 3600)
        let yesterday = show(saved: saved(paused, pairingID: pairing.id, updatedAt: now.addingTimeInterval(-86400)), pairing: pairing)
        #expect(yesterday.status?.mac?.deskSecondsToday == nil)
        #expect(yesterday.status?.mac?.battery == 50)
    }

    @Test("連著但沒有新消息：3 小時後才算舊；沒連著立刻算舊")
    func staleness() {
        let shared = saved(makeStatus(), pairingID: nil, updatedAt: now)
        #expect(!shared.isStale(at: now.addingTimeInterval(2.9 * 3600)))
        #expect(shared.isStale(at: now.addingTimeInterval(3 * 3600)))
        var lost = shared
        lost.connected = false
        #expect(lost.isStale(at: now))
    }

    @Test("時間軸：現在、暫停到點（換成恢復後的樣子）、變成舊資料")
    func timelineMoments() {
        let until = now.addingTimeInterval(1800)
        let status = makeStatus(.paused, locked: true, pausedUntil: until) {
            $0.presenter = .presenting
            $0.presentationStartedAt = now
        }
        let shared = saved(status, pairingID: nil, updatedAt: now)
        let moments = shared.timeline(from: now)
        #expect(moments.map(\.date) == [now, until, now.addingTimeInterval(3 * 3600)])
        #expect(moments[0].shared == shared)
        let resumed = moments[1].shared
        #expect(!resumed.isPaused(at: until))
        #expect(resumed.status?.presence == .waiting && resumed.status?.presenter == .enabled)
        #expect(resumed.status?.locked == true)
        #expect(resumed.status?.displayHeadline.isEmpty == false && resumed.status?.displayHeadline != status.displayHeadline)
        #expect(!resumed.isStale(at: until))
        #expect(moments[2].shared.isStale(at: moments[2].date))

        var lost = shared
        lost.connected = false
        #expect(lost.timeline(from: until.addingTimeInterval(1)).map(\.date) == [until.addingTimeInterval(1)])
    }

    @Test("內容沒變一分鐘最多寫一次鑰匙圈；變了馬上寫")
    func saveGate() {
        var gate = SaveGate()
        let shared = saved(makeStatus(), pairingID: pairing.id)
        #expect(gate.needsWrite(shared, at: now))
        gate.wrote(shared, at: now)
        #expect(!gate.needsWrite(shared, at: now.addingTimeInterval(59)))
        #expect(gate.needsWrite(shared, at: now.addingTimeInterval(60)))
        #expect(gate.needsWrite(saved(makeStatus(locked: true), pairingID: pairing.id), at: now.addingTimeInterval(1)))
        #expect(gate.needsWrite(saved(makeStatus(), pairingID: UUID()), at: now.addingTimeInterval(1)))
    }
}

struct WidgetRefreshTests {
    func shared(locked: Bool = false, pausedUntil: Date? = nil, connected: Bool = true) -> SharedStatus {
        SharedStatus(macName: "Mac", status: makeStatus(locked: locked, pausedUntil: pausedUntil), connected: connected, updatedAt: now)
    }

    func update(_ refresh: inout WidgetRefresh, _ shared: SharedStatus, at now: Date, outOfTime: Bool = false) -> WidgetRefresh.Plan {
        refresh.update(shared, at: now, outOfTime: outOfTime)
    }

    func ready() -> WidgetRefresh {
        var refresh = WidgetRefresh()
        _ = update(&refresh, shared(), at: now)
        return refresh
    }

    @Test("斷線 2 秒連回來：一次都不重畫")
    func briefDropCostsNothing() {
        var refresh = ready()
        let dropped = update(&refresh, shared(connected: false), at: now)
        #expect(dropped == .init(recheckAt: now.addingTimeInterval(20)))
        // 等待中又來一則一樣的，不重新起算
        #expect(update(&refresh, shared(connected: false), at: now.addingTimeInterval(1)) == dropped)
        #expect(update(&refresh, shared(), at: now.addingTimeInterval(2)) == .init())
        // 下一次斷線重新算 20 秒
        #expect(update(&refresh, shared(connected: false), at: now.addingTimeInterval(60)).recheckAt == now.addingTimeInterval(80))
    }

    @Test("斷線滿 20 秒重畫一次，連回來再一次；背景時間不夠就提前")
    func longDropRedraws() {
        var refresh = ready()
        _ = update(&refresh, shared(connected: false), at: now)
        #expect(update(&refresh, shared(connected: false), at: now.addingTimeInterval(20)) == .init(timelines: true))
        #expect(update(&refresh, shared(connected: false), at: now.addingTimeInterval(40)) == .init())
        #expect(update(&refresh, shared(), at: now.addingTimeInterval(50)) == .init(timelines: true))
        #expect(update(&refresh, shared(connected: false), at: now.addingTimeInterval(60), outOfTime: true) == .init(timelines: true))
    }

    @Test("斷線等待中狀態真的變了：馬上重畫；只有暫停變了才動控制中心")
    func realChangesAreImmediate() {
        var refresh = ready()
        _ = update(&refresh, shared(connected: false), at: now)
        #expect(update(&refresh, shared(locked: true), at: now.addingTimeInterval(3)) == .init(timelines: true))
        let paused = shared(pausedUntil: now.addingTimeInterval(60))
        #expect(update(&refresh, paused, at: now.addingTimeInterval(4)) == .init(timelines: true, controls: true))
        // 暫停到點：小工具的時間軸自己會換，控制中心的開關要請系統更新
        #expect(update(&refresh, paused, at: now.addingTimeInterval(61)) == .init(controls: true))
    }

    @Test("App 重開後接著用：狀態一樣就不重畫；換配對一定重畫")
    func survivesRelaunch() {
        var next = WidgetRefresh(stored: ready().stored)
        #expect(update(&next, shared(), at: now) == .init())
        var other = shared()
        other.pairingID = UUID()
        #expect(update(&next, other, at: now).timelines)
    }
}

// MARK: - 手錶

struct WatchSyncTests {
    let pairing = PairingInfo.generate(macName: "Mac")

    /// 照 App 的做法跑：回傳有沒有送。
    func offer(_ sync: inout WatchSync, _ status: LinkStatus?, pro: Bool? = true, after seconds: TimeInterval) -> WatchSync.Decision {
        let at = now.addingTimeInterval(seconds)
        let decision = sync.update(pairing: pairing, status: status, pro: pro, at: at)
        if decision == .send { sync.markSent(at: at) }
        return decision
    }

    func presenting(volume: Double) -> LinkStatus {
        makeStatus(.paused) {
            $0.presenter = .presenting
            $0.volume = MacVolume(level: volume, muted: false, adjustable: true)
        }
    }

    @Test("自動鎖定：先來一則還沒鎖的，1 秒後那則鎖上的也要立刻送")
    func lockIsNeverThrottled() {
        var sync = WatchSync()
        #expect(offer(&sync, makeStatus(.away, event: .lockedAway), after: 0) == .send)
        #expect(offer(&sync, makeStatus(.away, locked: true), after: 1) == .send)
        #expect(offer(&sync, makeStatus(.away, locked: true, pausedUntil: now.addingTimeInterval(900)), after: 2) == .send)
    }

    @Test("只有音量在變：5 秒內不送，期滿送最後一筆，之後不重複送")
    func volumeIsThrottledButNotLost() {
        var sync = WatchSync()
        #expect(offer(&sync, presenting(volume: 0.1), after: 0) == .send)
        #expect(offer(&sync, presenting(volume: 0.2), after: 1) == .wait(4))
        #expect(offer(&sync, presenting(volume: 0.3), after: 3) == .wait(2))
        #expect(sync.decision(at: now.addingTimeInterval(5)) == .send)
        #expect(sync.latest.status?.volume?.level == 0.3)
        sync.markSent(at: now.addingTimeInterval(5))
        #expect(sync.decision(at: now.addingTimeInterval(20)) == .skip)
    }

    @Test("訊號強度、時間、電量不同不送；平常切換 App 也不送")
    func noiseIsSkipped() {
        func near(rssi: Int, app: String, battery: Int, sentAt: Date) -> LinkStatus {
            makeStatus(.near, sentAt: sentAt) {
                $0.detail = StatusDetail(kind: .near, devices: ["iPhone"], rssi: rssi)
                $0.frontApp = app
                $0.mac = MacInfo(battery: battery)
            }
        }
        var sync = WatchSync()
        _ = offer(&sync, near(rssi: -52, app: "Safari", battery: 80, sentAt: now), after: 0)
        #expect(offer(&sync, near(rssi: -60, app: "Mail", battery: 79, sentAt: now.addingTimeInterval(9)), after: 9) == .skip)
    }

    @Test("Pro 改變時那一包仍帶著狀態；換配對、取消配對立刻送而且不帶舊狀態")
    func packageIsAlwaysComplete() {
        var sync = WatchSync()
        _ = offer(&sync, makeStatus(locked: true), pro: nil, after: 0)
        #expect(offer(&sync, nil, pro: true, after: 1) == .send)
        #expect(sync.latest.status?.locked == true)
        #expect(sync.update(pairing: .generate(macName: "Mac"), status: nil, pro: nil, at: now.addingTimeInterval(2)) == .send)
        #expect(sync.latest.status == nil && sync.latest.pro == true)
        sync.markSent(at: now.addingTimeInterval(2))
        #expect(sync.update(pairing: nil, status: makeStatus(), pro: nil, at: now.addingTimeInterval(3)) == .send)
        #expect(sync.latest.status == nil)
    }

    @Test("手錶：舊的不蓋新的；時間寫 Mac 送出的時間，不會是未來")
    func watchKeepsTheNewest() {
        let old = makeStatus(locked: true, sentAt: now.addingTimeInterval(-7200))
        let first = WatchSync.receive(old, held: nil, heldUpdate: nil, now: now)
        #expect(first == .init(status: old, lastUpdate: now.addingTimeInterval(-7200), applied: true))
        #expect(WatchSync.needsRefresh(lastUpdate: first.lastUpdate, now: now))

        let fresh = makeStatus(sentAt: now.addingTimeInterval(5))
        let second = WatchSync.receive(fresh, held: old, heldUpdate: first.lastUpdate, now: now)
        #expect(second == .init(status: fresh, lastUpdate: now, applied: true))
        #expect(WatchSync.receive(old, held: fresh, heldUpdate: now, now: now) == .init(status: fresh, lastUpdate: now, applied: false))
    }

    @Test("Mac 時鐘曾經快一小時、後來調好：之後的狀態不會一直被當成舊的")
    func recoversFromFutureClock() {
        let future = makeStatus(sentAt: now.addingTimeInterval(3600))
        #expect(WatchSync.receive(makeStatus(locked: true), held: future, heldUpdate: now, now: now).applied)
    }
}

struct RelayTimingTests {
    @Test("iPhone 一定比手錶早放棄，訊息晚到也一樣；翻頁不會晚很久才翻",
          arguments: [LinkCommand.presenter(.next), .goToSlide(3), .lock, .pause(minutes: 15), .status])
    func phoneGivesUpFirst(command: LinkCommand) {
        #expect(RelayTiming.phoneSend(command) + 0.5 <= RelayTiming.watchWait(command))
        guard command.isSlideControl else {
            #expect(RelayTiming.phoneRemaining(command, sentAt: now.addingTimeInterval(-60), now: now) == RelayTiming.phoneSend(command))
            return
        }
        #expect(RelayTiming.watchWait(command) + RelayTiming.watchDirect(command) <= 7)
        for late in stride(from: 0.0, through: 5, by: 0.25) {
            guard let left = RelayTiming.phoneRemaining(command, sentAt: now.addingTimeInterval(-late), now: now) else {
                #expect(late > 2)
                continue
            }
            #expect(late + left < RelayTiming.watchWait(command))
        }
    }
}

// MARK: - 簡報

struct PresenterGateTests {
    @Test("斷線期間最多一筆在等，3.5 秒過期；連著時不擋")
    func onlyOneTurnWaits() throws {
        var gate = PresenterTurnGate()
        func press(connected: Bool, after seconds: TimeInterval) -> PresenterTurnGate.Ticket? {
            gate.begin(connected: connected, at: now.addingTimeInterval(seconds))
        }
        let first = try #require(press(connected: true, after: 0))
        #expect(press(connected: true, after: 0) != nil)
        // 斷線前送出、還沒回覆的也算在等
        #expect(press(connected: false, after: 1) == nil)
        #expect(press(connected: false, after: 3.6) != nil)
        gate.end(first)
        #expect(press(connected: false, after: 4) == nil)
    }

    @Test("藍牙已經斷了、系統還沒說：畫面上還是連著，但前一筆等太久就先不收，連回來才不會連翻好幾頁")
    func silentDropDoesNotPileUp() {
        var gate = PresenterTurnGate()
        let taken = [0, 0.3, 0.7, 1.1].map { gate.begin(connected: true, at: now.addingTimeInterval($0)) != nil }
        #expect(taken == [true, true, false, false])
    }

    @Test("連著的時候連按八次，每次 0.1 秒就有回覆：八次都送")
    func quickTurnsPass() {
        var gate = PresenterTurnGate()
        for step in 0..<8 {
            let at = Double(step) * 0.15
            let ticket = gate.begin(connected: true, at: now.addingTimeInterval(at))
            #expect(ticket != nil)
            if let ticket { gate.end(ticket) }
        }
    }

    @Test("送完就放開，下一筆可以送")
    func endReleasesTheGate() throws {
        var gate = PresenterTurnGate()
        let first = gate.begin(connected: false, at: now)
        gate.end(try #require(first))
        let second = gate.begin(connected: false, at: now.addingTimeInterval(0.1))
        #expect(second != nil)
    }

    @Test("雷射筆：送失敗下一輪就補、停住每秒補一筆、沒動不重送")
    func pointerResends() throws {
        func at(_ ms: Double) -> Date { now.addingTimeInterval(ms / 1000) }
        var gate = PointerSendGate()
        #expect(gate.due(at: now) == nil)
        gate.move(to: PointerUpdate(mode: .laser, x: 0.1, y: 0.1))
        gate.didSend(try #require(gate.due(at: at(0))))
        gate.move(to: PointerUpdate(mode: .laser, x: 0.9, y: 0.9))
        #expect(gate.due(at: at(5)) == nil)
        // 16 毫秒時該送，但藍牙忙沒送出去（沒呼叫 didSend）；手指停住了，下一輪還是要補
        #expect(gate.due(at: at(16)) != nil)
        let retry = try #require(gate.due(at: at(32)))
        #expect(retry.x == 0.9 && retry.sentAt == at(32))
        gate.didSend(retry)
        #expect(gate.due(at: at(48)) == nil)
        #expect(gate.due(at: at(1033)) != nil)
        gate.reset()
        #expect(gate.due(at: at(3000)) == nil)
    }
}

// MARK: - 鎖定按鈕

struct LockCardStateTests {
    typealias Reply = Result<LinkStatus, LinkCentral.Failure>
    let unlocked = Reply.success(makeStatus())

    func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

    /// 按下、0.1 秒後 Mac 回覆「收到了」（這時螢幕還沒鎖）。
    func confirming() -> LockCardState {
        var card = LockCardState()
        card.press(at: at(0))
        card.replied(unlocked, at: at(0.1))
        return card
    }

    @Test("Mac 收到不算鎖上，Mac 說鎖著才算；解鎖後回到平常")
    func onlyTheMacDecides() {
        var card = confirming()
        #expect(card.phase == .confirming && card.isBusy)
        let lockedAt = at(0.3)
        card.received(makeStatus(locked: true) { $0.mac = MacInfo(lastLockedAt: lockedAt) })
        #expect(card.phase == .locked(lockedAt))
        #expect(card.nextPoll == nil)
        card.received(makeStatus())
        #expect(card.phase == .idle)
    }

    @Test("推送比回覆先到：不會從已鎖定退回等待中")
    func lateReplyDoesNotRollBack() {
        var card = LockCardState()
        card.press(at: at(0))
        card.received(makeStatus(locked: true))
        card.replied(unlocked, at: at(0.5))
        #expect(card.isLocked)
    }

    @Test("推送掉了：2 秒問一次就知道鎖上了")
    func asksWhenPushIsLost() {
        var card = confirming()
        let asks = [2, 2.1, 3].map { card.poll(at: at($0)) }
        #expect(asks == [false, true, false])
        card.answered(.success(makeStatus(locked: true)))
        #expect(card.isLocked)
    }

    @Test("螢幕保護程式模式 3.5 秒才鎖：第一次問還沒鎖不算失敗")
    func waitsForScreensaver() {
        var card = confirming()
        _ = card.poll(at: at(2.1))
        card.answered(unlocked)
        #expect(card.phase == .confirming)
        #expect(card.nextPoll == at(6.1))
        card.received(makeStatus(locked: true))
        #expect(card.isLocked)
    }

    @Test("一直沒鎖：第 6 秒問過才說沒鎖上；問不到就說不確定")
    func failsOnlyAfterAsking() {
        for (answer, failure) in [(unlocked, LockCardState.Failure.notLocked), (.failure(.timeout), .unsure)] {
            var card = confirming()
            _ = card.poll(at: at(2.1))
            card.answered(answer)
            #expect(card.isBusy)
            let asksAgain = card.poll(at: at(6.1))
            #expect(asksAgain)
            card.answered(answer)
            #expect(card.phase == .failed(failure))
            // 後來真的鎖上了，不要留著錯的訊息
            card.received(makeStatus(locked: true))
            #expect(card.isLocked)
        }
    }

    @Test("Mac 自己說沒鎖成：不用等到第 6 秒")
    func macReportsFailure() {
        var card = confirming()
        card.received(makeStatus { $0.notice = LinkNotice.lockFailed.rawValue })
        #expect(card.phase == .failed(.notLocked))
    }

    @Test("沒回覆 1.5 秒後說在找 Mac；連不上就說原因；再按一次重新開始")
    func searchingThenFailure() {
        var card = LockCardState()
        card.press(at: at(0))
        #expect(card.nextPoll == at(1.5))
        let asks = card.poll(at: at(1.5))
        #expect(!asks)
        #expect(card.phase == .searching && card.nextPoll == nil)
        card.replied(.failure(.timeout), at: at(10))
        #expect(card.phase == .failed(.notSent(LinkCentral.Failure.timeout.message)))
        card.press(at: at(12))
        #expect(card.phase == .sending)
    }

    @Test("問 Mac 的時限排得進兩次詢問之間")
    func askFitsBetweenPolls() {
        #expect(LockCardState.firstAsk + LockCardState.askTimeout < LockCardState.lastAsk)
    }
}

// MARK: - 通知

struct PhoneNoticeTests {
    func plan(_ presence: MacPresence = .away, locked: Bool = false, pausedUntil: Date? = nil, event: LinkEvent? = nil,
              change: (inout LinkStatus) -> Void = { _ in }) -> PhoneNotice.Plan {
        PhoneNotice.plan(for: makeStatus(presence, locked: locked, pausedUntil: pausedUntil, event: event, change: change), now: now)
    }

    @Test("自動鎖定不出聲、沒有按鈕；電量只在快沒電又沒在充時才寫")
    func autoLock() throws {
        let notice = try #require(plan(event: .lockedAway).post.first)
        #expect(notice.id == .locked && notice.title == "Mac" && !notice.sound && !notice.offersLock)
        func body(_ battery: Int, charging: Bool?) -> String? {
            plan(event: .lockedAway) { $0.mac = MacInfo(battery: battery, charging: charging) }.post.first?.body
        }
        #expect(body(18, charging: false)?.contains("18%") == true)
        #expect(body(21, charging: false) == notice.body)
        #expect(body(18, charging: true) == notice.body)
    }

    @Test("回來解鎖或手動鎖定就收掉「已自動鎖定」；解鎖那則沒收到，看狀態也知道人回來了")
    func returningClearsLockNotice() {
        #expect(plan(.near, event: .unlocked).remove.contains(.locked))
        #expect(plan(locked: true, event: .lockedManually).remove.contains(.locked))
        #expect(plan(.near).remove.contains(.locked))
        #expect(!plan(locked: true).remove.contains(.locked))
        #expect(!plan(.near, locked: true).remove.contains(.locked))
        #expect(!plan(event: .lockedAway).remove.contains(.locked))
    }

    @Test("有人解鎖：出聲、有按鈕、寫得出發生的時間，而且任何狀態都不會自動收掉它")
    func unlockedWhileAway() throws {
        let live = try #require(plan(event: .unlockedWhileAway).post.first)
        #expect(live.id == .unlockedWhileAway && live.sound && live.offersLock)
        let earlier = now.addingTimeInterval(-3600)
        let late = try #require(plan(event: .unlockedWhileAway) { $0.eventAt = earlier }.post.first)
        #expect(late.body.contains(StatusClock.text(earlier, now: now)))
        #expect(late.offersLock)
        // 補送時已經又鎖上了：照樣要讓人知道，但不用再鎖
        #expect(plan(locked: true, event: .unlockedWhileAway) { $0.eventAt = earlier }.post.first?.offersLock == false)
        for event in [LinkEvent.lockedAway, .lockedManually, .unlocked, nil] {
            #expect(!plan(.near, locked: event != .unlocked, event: event).remove.contains(.unlockedWhileAway))
        }
    }

    @Test("暫停中離開：寫到幾點、有按鈕；鎖上、回來或暫停結束就收掉")
    func pausedAway() throws {
        let until = now.addingTimeInterval(1800)
        let posted = plan(.paused, pausedUntil: until) { $0.notice = LinkNotice.pausedAway.rawValue }
        let notice = try #require(posted.post.first)
        #expect(notice.id == .pausedAway && notice.offersLock)
        #expect(notice.body.contains(StatusClock.text(until, now: now)))
        #expect(!posted.remove.contains(.pausedAway))
        #expect(!plan(.paused, pausedUntil: until).remove.contains(.pausedAway))
        #expect(plan(.paused, locked: true, pausedUntil: until).remove.contains(.pausedAway))
        #expect(plan(.away).remove.contains(.pausedAway))
    }

    @Test("Mac 每則狀態都帶著同一個提醒：只響一次；解決後再發生、中間手機沒連著但其實是另一次，都要再響")
    func ongoingNoticeSoundsOnce() {
        var told: String?
        func posts(_ change: @escaping (inout LinkStatus) -> Void) -> [PhoneNotice.ID] {
            let plan = PhoneNotice.plan(for: makeStatus(.away, change: change), told: told, now: now)
            told = plan.told
            return plan.post.map(\.id)
        }
        func paused(_ minutes: Double, app: String = "Safari") -> [PhoneNotice.ID] {
            posts {
                $0.notice = LinkNotice.pausedAway.rawValue
                $0.pausedUntil = now.addingTimeInterval(minutes * 60)
                $0.frontApp = app
            }
        }
        #expect(paused(30) == [.pausedAway])
        #expect(paused(30, app: "Mail").isEmpty)
        #expect(paused(90) == [.pausedAway])
        func failed(lastLocked: Double) -> [PhoneNotice.ID] {
            posts {
                $0.notice = LinkNotice.lockFailed.rawValue
                $0.mac = MacInfo(lastLockedAt: now.addingTimeInterval(lastLocked))
            }
        }
        #expect(failed(lastLocked: -600) == [.lockFailed])
        #expect(failed(lastLocked: -600).isEmpty)
        #expect(failed(lastLocked: -60) == [.lockFailed])
        #expect(posts { _ in }.isEmpty && told == nil)
        #expect(failed(lastLocked: -60) == [.lockFailed])
        // 人回來了、Mac 也不再提醒：收掉。沒說過的話（手機自己發的「沒有鎖定」）不能收
        #expect(PhoneNotice.plan(for: makeStatus(.near), told: told, now: now).remove.contains(.lockFailed))
        #expect(!PhoneNotice.plan(for: makeStatus(.near), now: now).remove.contains(.lockFailed))
    }

    @Test("沒鎖上：出聲、有按鈕，真的鎖上才收掉；認不得的提醒不發通知")
    func lockFailed() {
        let failed = plan { $0.notice = LinkNotice.lockFailed.rawValue }
        #expect(failed.post.map(\.id) == [.lockFailed])
        #expect(failed.post.first?.sound == true && failed.post.first?.offersLock == true)
        #expect(!plan().remove.contains(.lockFailed))
        #expect(plan(locked: true).remove.contains(.lockFailed))
        #expect(plan { $0.notice = "某個新版才有的" }.post.isEmpty)
    }

    @Test("按通知上的「立即鎖定」：換掉同一則，失敗才留按鈕")
    func lockResultReplaces() {
        func result(_ phase: LockCardState.Phase) -> PhoneNotice? {
            PhoneNotice.lockResult(phase, macName: "Mac", replacing: .unlockedWhileAway)
        }
        #expect(result(.confirming) == nil)
        #expect(result(.locked(now))?.id == .unlockedWhileAway)
        #expect(result(.locked(now))?.offersLock == false)
        #expect(result(.failed(.notSent("藍牙沒有開啟")))?.body.contains("藍牙沒有開啟") == true)
        for failure in [LockCardState.Failure.notSent("x"), .notLocked, .unsure] {
            #expect(result(.failed(failure))?.offersLock == true)
        }
    }
}

// MARK: - 連不上時的說明

struct ConnectionHintTests {
    func hint(_ state: LinkCentral.State, _ problem: LinkProblem? = nil, lostFor: TimeInterval? = 60) -> ConnectionHint? {
        .make(state: state, problem: problem, lostFor: lostFor)
    }

    @Test("連著或剛斷線不說；滿 10 秒才說找不到 Mac")
    func quietAtFirst() {
        #expect(hint(.connected, .macNotFound) == nil)
        #expect(hint(.connecting, lostFor: 9) == nil)
        #expect(hint(.connecting, lostFor: nil) == nil)
        #expect(hint(.connecting, lostFor: 10)?.action == .reconnect)
    }

    @Test("確定的原因馬上說，按鈕對得上做得到的事")
    func actionsMatchCauses() {
        #expect(hint(.unauthorized, lostFor: nil)?.action == .openSettings)
        // App 不能把人帶到系統的藍牙開關
        #expect(hint(.bluetoothOff, lostFor: nil) != nil)
        #expect(hint(.bluetoothOff, .notRecognized)?.action == nil)
        #expect(hint(.idle, .unpairedByMac, lostFor: 0)?.action == .rescan)
        #expect(hint(.connecting, .notRecognized, lostFor: 0)?.action == .rescan)
        #expect(hint(.connecting, .presenceNotRunning, lostFor: 0)?.action == .reconnect)
    }

    #if os(macOS)
    @Test("圖示名稱都存在（打錯字畫面會是空的）")
    func symbolsExist() {
        let hints = [hint(.bluetoothOff), hint(.unauthorized), hint(.idle, .unpairedByMac), hint(.idle, .notRecognized),
                     hint(.idle, .presenceNotRunning), hint(.idle, .clockSkew), hint(.idle)]
        for hint in hints {
            #expect(hint.flatMap { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) } != nil, "\(hint?.symbol ?? "沒有說明")")
        }
    }
    #endif
}

struct ProBadgeTests {
    @Test("還沒讀完購買紀錄：照上次的；上次也不知道就先不放")
    func usesLastKnownUntilLoaded() {
        #expect(!ProAccess.showsBadge(loaded: false, isPro: false, lastKnownPro: true))
        #expect(!ProAccess.showsBadge(loaded: false, isPro: false, lastKnownPro: nil))
        #expect(ProAccess.showsBadge(loaded: false, isPro: false, lastKnownPro: false))
        #expect(ProAccess.showsBadge(loaded: true, isPro: false, lastKnownPro: true))
        #expect(!ProAccess.showsBadge(loaded: true, isPro: true, lastKnownPro: false))
    }
}
