import CryptoKit
import Foundation
import Testing
@testable import PresenceLink

struct InputPacketTests {
    private let pairing = PairingInfo.generate(macName: "Mac")

    private func roundTrip(_ events: [InputEvent]) throws -> [InputEvent] {
        let packet = InputPacket(events: events, sentAt: Date(timeIntervalSince1970: 1_800_000_000.25))
        let frame = try InputFrame.make(packet, pairing: pairing)
        return try #require(InputFrame.open(frame, key: pairing.symmetricKey)).events
    }

    @Test(arguments: [
        InputEvent.move(dx: 12.5, dy: -3.25),
        .scroll(dx: -1.5, dy: 40, phase: .began),
        .scroll(dx: 0, dy: -7.125, phase: .changed),
        .scrollEnded(vx: -120, vy: 2400),
        .stopScrolling,
        .click(.left),
        .click(.right),
        .button(.left, down: true),
        .button(.middle, down: false),
        .key(.returnKey, []),
        .key(.left, [.command, .shift]),
        .shortcut("c", [.command]),
        .shortcut("ㄅ", [.control, .option]),
        .text("Hello 你好 👩‍💻"),
        .gesture(.missionControl),
        .gesture(.nextSpace),
    ])
    func everyEventSurvivesTheTrip(_ event: InputEvent) throws {
        #expect(try roundTrip([event]) == [event])
    }

    @Test func eventsKeepTheirOrder() throws {
        let events: [InputEvent] = [.button(.left, down: true), .move(dx: 1, dy: 2), .button(.left, down: false), .text("a")]
        #expect(try roundTrip(events) == events)
    }

    @Test func sentAtSurvivesTheTrip() throws {
        let sentAt = Date(timeIntervalSince1970: 1_800_000_000.125)
        let frame = try InputFrame.make(InputPacket(events: [.click(.left)], sentAt: sentAt), pairing: pairing)
        #expect(InputFrame.open(frame, key: pairing.symmetricKey)?.sentAt == sentAt)
    }

    @Test func frameStartsWithThePairingID() throws {
        let frame = try InputFrame.make(InputPacket(events: [.click(.left)]), pairing: pairing)
        #expect(PointerFrame.pairingID(of: frame) == pairing.id)
    }

    @Test func typedTextIsNotReadableOnTheWire() throws {
        let frame = try InputFrame.make(InputPacket(events: [.text("hunter2-secret")]), pairing: pairing)
        #expect(frame.range(of: Data("hunter2".utf8)) == nil)
    }

    @Test func wrongKeyIsRejected() throws {
        let frame = try InputFrame.make(InputPacket(events: [.click(.left)]), pairing: pairing)
        #expect(InputFrame.open(frame, key: PairingInfo.generate(macName: "Other").symmetricKey) == nil)
    }

    @Test func tamperedFrameIsRejected() throws {
        var frame = try InputFrame.make(InputPacket(events: [.click(.left)]), pairing: pairing)
        frame[frame.count - 1] ^= 0xFF
        #expect(InputFrame.open(frame, key: pairing.symmetricKey) == nil)
    }

    @Test func pointerFramesAreNotInputFrames() throws {
        let frame = try PointerFrame.make(PointerUpdate(mode: .laser, x: 0.5, y: 0.5), pairing: pairing)
        #expect(InputFrame.open(frame, key: pairing.symmetricKey) == nil)
    }

    @Test func inputFramesAreNotPointerFrames() throws {
        let frame = try InputFrame.make(InputPacket(events: [.move(dx: 1, dy: 1)]), pairing: pairing)
        #expect(PointerFrame.open(frame, key: pairing.symmetricKey) == nil)
    }

    @Test func commandFramesAreNotInputFrames() throws {
        let request = try RequestFrame.make(LinkRequest(.lock), pairing: pairing)
        #expect(InputFrame.open(request.encoded, key: pairing.symmetricKey) == nil)
    }

    /// 新版手機多了舊版 Mac 不認得的事件時，跳過那一筆，其他照常處理。
    @Test func unknownEventsAreSkipped() throws {
        var plain = InputPacket(events: [.click(.left)]).plain
        plain.append(contentsOf: [0xEE, 2, 0xAA, 0xBB])
        plain.append(contentsOf: InputEvent.click(.right).encoded)
        #expect(InputPacket(plain: plain)?.events == [.click(.left), .click(.right)])
    }

    @Test func truncatedEventEndsThePacketWithoutCrashing() {
        var plain = InputPacket(events: [.click(.left)]).plain
        plain.append(contentsOf: [1, 4, 0x00])   // 說有 4 個位元組，只有 1 個
        #expect(InputPacket(plain: plain)?.events == [.click(.left)])
    }

    @Test func unknownVersionIsRejected() {
        var plain = InputPacket(events: [.click(.left)]).plain
        plain[0] = 99
        #expect(InputPacket(plain: plain) == nil)
    }

    @Test func movesKeepSubPointPrecision() throws {
        #expect(try roundTrip([.move(dx: 0.125, dy: -0.375)]) == [.move(dx: 0.125, dy: -0.375)])
    }

    @Test func movesBeyondTheRangeAreClamped() throws {
        guard case .move(let dx, let dy) = try roundTrip([.move(dx: 99_999, dy: -99_999)]).first else {
            Issue.record("應該還是一筆移動")
            return
        }
        #expect(dx == InputEvent.moveLimit)
        #expect(dy == -InputEvent.moveLimit)
    }
}

struct InputOutboxTests {
    @Test func consecutiveMovesMergeIntoOne() {
        var outbox = InputOutbox()
        outbox.add(.move(dx: 1, dy: 2))
        outbox.add(.move(dx: 3, dy: -5))
        do {
            let taken = outbox.take(maxBytes: 200)
            #expect(taken == [.move(dx: 4, dy: -3)])
        }
    }

    @Test func movesDoNotMergeAcrossAClick() {
        var outbox = InputOutbox()
        outbox.add(.move(dx: 1, dy: 0))
        outbox.add(.click(.left))
        outbox.add(.move(dx: 2, dy: 0))
        do {
            let taken = outbox.take(maxBytes: 200)
            #expect(taken == [.move(dx: 1, dy: 0), .click(.left), .move(dx: 2, dy: 0)])
        }
    }

    @Test func mergedMovesNeverExceedTheEncodableRange() {
        var outbox = InputOutbox()
        outbox.add(.move(dx: InputEvent.moveLimit - 1, dy: 0))
        outbox.add(.move(dx: 10, dy: 0))
        let events = outbox.take(maxBytes: 200)
        #expect(events.count == 2)
    }

    @Test func consecutiveScrollsMergeAndKeepTheFirstPhase() {
        var outbox = InputOutbox()
        outbox.add(.scroll(dx: 0, dy: 3, phase: .began))
        outbox.add(.scroll(dx: 1, dy: 4, phase: .changed))
        do {
            let taken = outbox.take(maxBytes: 200)
            #expect(taken == [.scroll(dx: 1, dy: 7, phase: .began)])
        }
    }

    @Test func aNewScrollDoesNotMergeIntoTheOneBefore() {
        var outbox = InputOutbox()
        outbox.add(.scroll(dx: 0, dy: 3, phase: .changed))
        outbox.add(.scroll(dx: 0, dy: 4, phase: .began))
        let taken = outbox.take(maxBytes: 200)
        #expect(taken.count == 2)
    }

    @Test func takeStopsBeforeTheBudgetRunsOut() {
        var outbox = InputOutbox()
        outbox.add(.click(.left))
        outbox.add(.click(.right))
        let size = InputEvent.click(.left).encoded.count
        do {
            let taken = outbox.take(maxBytes: size + 1)
            #expect(taken == [.click(.left)])
        }
        do {
            let taken = outbox.take(maxBytes: size + 1)
            #expect(taken == [.click(.right)])
        }
        #expect(outbox.isEmpty)
    }

    @Test func longTextIsSplitButNothingIsLost() {
        var outbox = InputOutbox()
        let text = String(repeating: "鍵盤🙂", count: 100)
        outbox.add(.text(text))
        var received = ""
        while !outbox.isEmpty {
            let events = outbox.take(maxBytes: 120)
            #expect(!events.isEmpty)
            for case .text(let piece) in events { received += piece }
        }
        #expect(received == text)
    }

    @Test func splittingTextNeverBreaksACharacter() {
        let family = "👨‍👩‍👧‍👦"
        let pieces = InputEvent.split(text: String(repeating: family, count: 20), maxBytes: 40)
        #expect(pieces.count > 1)
        for piece in pieces {
            #expect(piece.allSatisfy { String($0) == family })
            #expect(piece.utf8.count <= 40)
        }
    }

    /// 比上限還大的單一字元也要送得出去，不能卡住後面的事件。
    @Test func oversizedSingleCharacterDoesNotBlockTheQueue() {
        var outbox = InputOutbox()
        let huge = "a" + String(repeating: "\u{0301}", count: 200)
        outbox.add(.text(huge))
        outbox.add(.click(.left))
        var events: [InputEvent] = []
        for _ in 0..<10 where !outbox.isEmpty { events += outbox.take(maxBytes: 100) }
        #expect(outbox.isEmpty)
        #expect(events.last == .click(.left))
    }

    @Test func takeFromAnEmptyOutboxIsEmpty() {
        var outbox = InputOutbox()
        let taken = outbox.take(maxBytes: 200)
        #expect(taken.isEmpty)
    }
}

/// 藍牙偶爾斷一兩秒（2026-11-08 實測 1.6–2.1 秒）：打的字留著等連回來，游標與點擊丟掉。
struct InputRelayTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func live() -> InputRelay {
        var relay = InputRelay()
        relay.connected()
        return relay
    }

    @Test func refusesInputBeforeConnecting() {
        var relay = InputRelay()
        let accepted = relay.add([.text("a")])
        #expect(!accepted)
        #expect(relay.isEmpty)
    }

    @Test func queuesEverythingWhileConnected() {
        var relay = live()
        let accepted = relay.add([.move(dx: 1, dy: 0), .text("a")])
        #expect(accepted)
        let taken = relay.take(maxBytes: 200)
        #expect(taken == [.move(dx: 1, dy: 0), .text("a")])
    }

    @Test func shortDropKeepsTypingAndDropsPointer() {
        var relay = live()
        relay.add([.move(dx: 1, dy: 0), .click(.left), .text("ab"), .key(.returnKey, [])])
        relay.disconnected(at: t0, willReconnect: true)
        #expect(relay.isHolding)
        let accepted = relay.add([.text("c"), .move(dx: 2, dy: 0), .gesture(.missionControl), .shortcut("v", [.command])])
        #expect(accepted)
        relay.connected()
        #expect(!relay.isHolding)
        let taken = relay.take(maxBytes: 200)
        #expect(taken == [.text("ab"), .key(.returnKey, []), .text("c"), .shortcut("v", [.command])])
    }

    @Test func sendsNothingWhileDisconnected() {
        var relay = live()
        relay.disconnected(at: t0, willReconnect: true)
        relay.add([.text("a")])
        let taken = relay.take(maxBytes: 200)
        #expect(taken.isEmpty)
        #expect(!relay.isEmpty)
    }

    @Test func dropOutlastingTheGraceLosesTheTyping() {
        var relay = live()
        relay.disconnected(at: t0, willReconnect: true)
        relay.add([.text("a")])
        let lostEarly = relay.expire(at: t0.addingTimeInterval(InputRelay.grace - 0.1))
        #expect(!lostEarly)
        #expect(relay.isHolding)
        let lost = relay.expire(at: t0.addingTimeInterval(InputRelay.grace))
        #expect(lost)
        #expect(!relay.isHolding)
        #expect(relay.isEmpty)
        let accepted = relay.add([.text("b")])
        #expect(!accepted)
    }

    @Test func expiringWithNothingTypedLosesNothing() {
        var relay = live()
        relay.disconnected(at: t0, willReconnect: true)
        relay.add([.move(dx: 3, dy: 3)])
        let lost = relay.expire(at: t0.addingTimeInterval(InputRelay.grace))
        #expect(!lost)
        #expect(!relay.isHolding)
    }

    /// 重連途中又斷一次（例如打招呼沒回應）：從第一次斷線算起，不重新計時。
    @Test func droppingAgainKeepsTheFirstDeadline() {
        var relay = live()
        relay.disconnected(at: t0, willReconnect: true)
        relay.disconnected(at: t0.addingTimeInterval(5), willReconnect: true)
        relay.add([.text("a")])
        let lost = relay.expire(at: t0.addingTimeInterval(InputRelay.grace))
        #expect(lost)
    }

    @Test func disconnectingForGoodLosesEverything() {
        var relay = live()
        relay.add([.text("a")])
        let lost = relay.disconnected(at: t0, willReconnect: false)
        #expect(lost)
        #expect(!relay.isHolding)
        #expect(relay.isEmpty)
        let accepted = relay.add([.text("b")])
        #expect(!accepted)
    }

    /// 還沒連上過（例如 Mac 太舊、沒有觸控板）就沒有要接著送的東西。
    @Test func dropBeforeEverConnectingDoesNotHold() {
        var relay = InputRelay()
        relay.disconnected(at: t0, willReconnect: true)
        #expect(!relay.isHolding)
        let accepted1 = relay.add([.text("a")])
        #expect(!accepted1)
    }
}

struct InputGuardTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func acceptsNewerPackets() {
        var guardian = PointerGuard()
        func accept(_ sentAt: Date) -> Bool { guardian.accept(sentAt: sentAt, now: now) }
        #expect(accept(now))
        #expect(accept(now.addingTimeInterval(0.01)))
    }

    @Test func rejectsReplayedPackets() {
        var guardian = PointerGuard()
        func accept(_ sentAt: Date) -> Bool { guardian.accept(sentAt: sentAt, now: now) }
        #expect(accept(now))
        #expect(!accept(now))
        #expect(!accept(now.addingTimeInterval(-0.01)))
    }

    @Test func rejectsPacketsFarFromTheMacClock() {
        var guardian = PointerGuard()
        func accept(_ sentAt: Date) -> Bool { guardian.accept(sentAt: sentAt, now: now) }
        #expect(!accept(now.addingTimeInterval(-31)))
        #expect(!accept(now.addingTimeInterval(31)))
    }
}

struct RemoteInputCommandTests {
    @Test func openingTheTrackpadNeedsProButClosingItNeverDoes() {
        #expect(LinkCommand.remoteInput(active: true).needsPro)
        #expect(!LinkCommand.remoteInput(active: false).needsPro)
    }

    @Test func statusWithoutRemoteInputMeansAnOlderMac() {
        let status = LinkStatus(macName: "Mac", presence: .near, summary: "", locked: false)
        #expect(status.remoteInputSupport == nil)
    }

    /// 存成字串：新版 Mac 多了狀態，舊版 iPhone 也還解得開整則狀態。
    @Test func unknownSupportValueStillDecodes() {
        var status = LinkStatus(macName: "Mac", presence: .near, summary: "", locked: false)
        status.remoteInput = "somethingNew"
        #expect(status.remoteInputSupport == nil)
        status.remoteInput = RemoteInputSupport.enabled.rawValue
        #expect(status.remoteInputSupport == .enabled)
    }
}
