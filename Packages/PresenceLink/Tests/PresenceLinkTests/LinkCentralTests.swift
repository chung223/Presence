import CoreBluetooth
import Foundation
import Testing
@testable import PresenceLink

@Suite("指令送出後的下一步")
struct LinkSendPlanTests {
    private func next(acked: Bool = true, elapsed: TimeInterval, attempt: Int = 1, error: WriteFailure? = nil,
                      relinked: Bool = false) -> LinkSendPlan.Step {
        LinkSendPlan.next(acked: acked, elapsed: elapsed, attempt: attempt, error: error, relinked: relinked)
    }

    @Test("收到了但沒回覆：先重寫，再重查服務，再不行才斷線")
    func lostReplyEscalates() {
        guard case .wait = next(elapsed: 0.5) else { Issue.record("正常的回覆時間內不能動"); return }
        #expect(next(elapsed: 1.3) == .rewrite)
        #expect(next(elapsed: 1.3, attempt: 2) == .relink)
        #expect(next(elapsed: 1.3, attempt: 3, relinked: true) == .disconnect)
    }

    @Test("Mac 一直沒確認收到：不能重寫也不能重查服務，只會排在後面")
    func unacknowledgedWriteOnlyDisconnects() {
        guard case .wait = next(acked: false, elapsed: 2) else { Issue.record("還沒到時間"); return }
        #expect(next(acked: false, elapsed: 2.6) == .disconnect)
    }

    @Test("寫入直接失敗：不用等，馬上修")
    func undeliveredRepairsImmediately() {
        #expect(next(acked: false, elapsed: 0, error: .undelivered) == .relink)
        #expect(next(acked: false, elapsed: 0, error: .undelivered, relinked: true) == .disconnect)
    }

    @Test("被拒收：第一次就是真的不接受；第二次以後，舊版 Mac 是在說「這個我收過了」")
    func rejectionDependsOnAttempt() {
        #expect(next(acked: false, elapsed: 0, error: .rejected(nil)) == .giveUp)
        #expect(next(acked: false, elapsed: 0, attempt: 2, error: .rejected(nil)) == .askStatus)
        #expect(next(acked: false, elapsed: 0, attempt: 2, error: .rejected(.clockSkew)) == .giveUp)
        #expect(next(acked: false, elapsed: 0, error: .rejected(.unknownPairing)) == .relink)
    }

    @Test("新舊版 Mac 的錯誤碼都認得出來")
    func classifiesWriteErrors() {
        func failure(_ code: Int) -> WriteFailure? { WriteFailure(NSError(domain: CBATTErrorDomain, code: code)) }
        #expect(WriteFailure(nil) == nil)
        for reason in LinkRejection.allCases {
            #expect(reason.attError.rawValue == reason.rawValue)
            #expect(failure(reason.rawValue) == .rejected(reason))
        }
        #expect(failure(CBATTError.Code.insufficientAuthentication.rawValue) == .rejected(nil))
        #expect(failure(CBATTError.Code.invalidHandle.rawValue) == .undelivered)
        #expect(WriteFailure(NSError(domain: CBErrorDomain, code: 3)) == .undelivered)
    }

    @Test("重新查服務之前寫的，晚到的結果不能算在新的打招呼頭上")
    func lateResultsKeepTheirRound() {
        let old = NSObject(), new = NSObject()
        let (command, hello) = (UUID(), UUID())
        var ledger = WriteLedger()
        ledger.add(command, round: 1, on: old)
        ledger.add(hello, round: 2, on: new)
        // 新特徵的結果先到
        let first = ledger.complete(on: new)
        #expect(first?.request == hello && first?.round == 2)
        let second = ledger.complete(on: old)
        #expect(second?.request == command && second?.round == 1)
        let none = ledger.complete(on: new)
        #expect(none == nil)
    }
}

/// 假的連線：照劇本決定每一次寫入 Mac 怎麼反應，最後一個反應會一直重複。
@MainActor
private final class FakeLink: LinkPort {
    enum Reaction {
        case reply
        /// 收到了，但回覆掉了。
        case replyLost
        /// 連「收到」都沒有。
        case nothing
        case fail(WriteFailure)
    }

    let outbox = LinkOutbox(timing: .init(reply: 0.05, ack: 0.1))
    var isReady = true
    var round = 1
    var relinked = false
    var script: [Reaction]
    private(set) var written: [LinkRequest] = []
    private(set) var repairs: [String] = []

    init(_ script: Reaction...) {
        self.script = script
        outbox.port = self
    }

    func refresh() {}

    func write(_ request: LinkRequest) -> Bool {
        written.append(request)
        let reaction = script.count > 1 ? script.removeFirst() : script[0]
        let round = round
        Task {
            switch reaction {
            case .reply:
                outbox.written(request.id, round: round, failure: nil)
                outbox.received(LinkStatus(macName: "Mac", presence: .near, summary: "", locked: false, replyTo: request.id),
                                replyTo: request.id)
            case .replyLost: outbox.written(request.id, round: round, failure: nil)
            case .nothing: break
            case .fail(let failure): outbox.written(request.id, round: round, failure: failure)
            }
        }
        return true
    }

    func relink(reason: String) {
        repairs.append("relink")
        comeBack(relinked: true)
    }

    func dropLink(reason: String) {
        repairs.append("drop")
        comeBack(relinked: false)
    }

    private func comeBack(relinked: Bool) {
        isReady = false
        round += 1
        self.relinked = relinked
        Task { connect() }
    }

    func connect() {
        isReady = true
        outbox.linkReady()
    }

    func send(_ command: LinkCommand, timeout: TimeInterval = 5) async -> LinkOutbox.Delivery {
        await outbox.deliver(LinkRequest(command), timeout: timeout)
    }
}

private extension LinkOutbox.Delivery {
    var succeeded: Bool { if case .success = result { true } else { false } }
    var failure: LinkCentral.Failure? { if case .failure(let failure) = result { failure } else { nil } }
}

@MainActor
@Suite("送指令：不通就自己修好再送")
struct LinkOutboxTests {
    @Test("回覆掉了：同一個編號再寫一次就好，不動連線")
    func lostReplyIsRewritten() async {
        let link = FakeLink(.replyLost, .reply)
        let delivery = await link.send(.presenter(.next))
        #expect(delivery.succeeded)
        #expect(link.written.count == 2)
        #expect(Set(link.written.map(\.id)).count == 1)
        #expect(link.repairs.isEmpty)
    }

    @Test("Presence 剛重開、寫不進去：重查服務後用同一個編號再送")
    func undeliveredCommandSurvivesRestart() async {
        let link = FakeLink(.fail(.undelivered), .reply)
        let delivery = await link.send(.lock)
        #expect(delivery.succeeded)
        #expect(Set(link.written.map(\.id)).count == 1)
        #expect(link.repairs == ["relink"])
    }

    @Test("Mac 完全沒反應：斷線重來再送，中間不重寫")
    func silentLinkIsDropped() async {
        let link = FakeLink(.nothing, .reply)
        let delivery = await link.send(.lock)
        #expect(delivery.succeeded)
        #expect(link.written.count == 2)
        #expect(link.repairs == ["drop"])
    }

    @Test("Presence 一直重開（編號都忘了）：翻頁最多再送一次，鎖定可以繼續試")
    func pageTurnsAreNotRepeatedAcrossRestarts() async {
        let page = FakeLink(.fail(.undelivered))
        #expect(await page.send(.presenter(.next)).failure == .timeout)
        #expect(page.written.count == 2)

        let lock = FakeLink(.fail(.undelivered), .fail(.undelivered), .reply)
        #expect(await lock.send(.lock).succeeded)
        #expect(lock.repairs == ["relink", "drop"])
    }

    @Test("舊版 Mac 退回重複的編號：改問現在的狀態，不當成失敗，也不再送原本的指令")
    func legacyDuplicateAsksForStatus() async {
        let link = FakeLink(.replyLost, .fail(.rejected(nil)), .reply)
        let delivery = await link.send(.presenter(.next))
        #expect(delivery.succeeded)
        #expect(link.written.map(\.command) == [.presenter(.next), .presenter(.next), .status])
        #expect(link.written[2].id != link.written[0].id)
    }

    @Test("第一次就被拒收：馬上回報，並重新打一次招呼查原因；重打過還是拒收就不再重打")
    func firstRejectionFailsAtOnce() async {
        let link = FakeLink(.fail(.rejected(nil)))
        #expect(await link.send(.lock).failure == .rejected)
        #expect(await link.send(.lock).failure == .rejected)
        #expect(link.written.count == 2)
        #expect(link.repairs == ["relink"])
        // 內容 Mac 看不懂，跟配對無關，連線不要動
        let undecodable = FakeLink(.fail(.rejected(.undecodable)))
        #expect(await undecodable.send(.lock).failure == .rejected)
        #expect(undecodable.repairs.isEmpty)
    }

    @Test("等連線的指令照按下的順序送")
    func waitingCommandsKeepOrder() async {
        let link = FakeLink(.reply)
        link.isReady = false
        async let first = link.send(.pause(minutes: 15))
        async let second = link.send(.resume)
        while link.outbox.waiting.count < 2 { await Task.yield() }
        let expected = link.outbox.waiting
        link.connect()
        let done = await [first.succeeded, second.succeeded]
        #expect(done == [true, true])
        #expect(link.written.map(\.command) == expected)
    }

    @Test("藍牙關掉：等著的馬上結束，不會等到時限")
    func failEndsEveryWait() async {
        let link = FakeLink(.nothing)
        link.isReady = false
        async let result = link.send(.lock, timeout: 60)
        while link.outbox.isEmpty { await Task.yield() }
        link.outbox.fail(.unauthorized)
        // 晚到的原因不蓋掉先發生的
        link.outbox.fail(.timeout)
        #expect(await result.failure == .unauthorized)
        #expect(link.written.isEmpty)
        #expect(link.outbox.isEmpty)
    }

    @Test("時限用完才連上：不能再送出去")
    func nothingIsSentAfterDeadline() async {
        let link = FakeLink(.reply)
        link.isReady = false
        #expect(await link.send(.presenter(.next), timeout: 0.05).failure == .timeout)
        link.connect()
        await Task.yield()
        #expect(link.written.isEmpty)
    }
}

@Suite("連不上時的規則")
struct LinkRecoveryRuleTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("打招呼被退回：陌生的馬上換下一台，自己的連續兩次才說不認得，時間差太多直接說")
    func helloRejection() {
        #expect(LinkRecovery.helloRejected(known: false, rejections: 0, reason: .unknownPairing) == .nextMac)
        #expect(LinkRecovery.helloRejected(known: true, rejections: 1, reason: .unknownPairing) == .retry)
        #expect(LinkRecovery.helloRejected(known: true, rejections: 2, reason: nil) == .slowDown(.notRecognized))
        #expect(LinkRecovery.helloRejected(known: true, rejections: 1, reason: .clockSkew) == .slowDown(.clockSkew))
    }

    @Test("服務是空的：重查四次就停，間隔越來越長到一分鐘；全部重查要在驗證時限內")
    func emptyServiceBacksOff() {
        let retries = (0..<10).map { LinkRecovery.serviceRetryDelay(afterRetries: $0) }
        #expect(retries.prefix(4).allSatisfy { $0 != nil } && retries.dropFirst(4).allSatisfy { $0 == nil })
        #expect(retries.compactMap(\.self).reduce(0, +) < LinkRecovery.prepareTimeout)
        #expect((1...6).map(LinkRecovery.emptyServiceDelay) == [5, 15, 30, 60, 60, 60])
    }

    @Test("被暫停過、剛醒來的計時器多留 2 秒，正常到期就停")
    func scanGraceOnlyAfterSuspension() {
        #expect(LinkRecovery.scanGrace(elapsed: 20.2) == nil)
        #expect(LinkRecovery.scanGrace(elapsed: 600) == 2)
    }

    @Test("被當成別人的 Mac：第一次只算一分鐘，一直被退回就加倍，最長一小時")
    func rejectionExpires() {
        #expect(LinkRecovery.isRejected(since: now, times: 1, now: now.addingTimeInterval(59)))
        #expect(!LinkRecovery.isRejected(since: now, times: 1, now: now.addingTimeInterval(61)))
        #expect(LinkRecovery.isRejected(since: now, times: 2, now: now.addingTimeInterval(119)))
        #expect(LinkRecovery.rejectionLifetime(times: 500) == 3600)
        // 手機的時間被往回調：不能一直算在內
        #expect(!LinkRecovery.isRejected(since: now, times: 1, now: now.addingTimeInterval(-3600)))
    }

    @Test("附近有別人的 Presence：不能為了它放掉自己的 Mac")
    func strangersWaitForOwnMac() {
        let (own, other, third) = (UUID(), UUID(), UUID())
        #expect(LinkRecovery.discovered(own, waitingFor: own, own: own) == .reconnect)
        #expect(LinkRecovery.discovered(other, waitingFor: own, own: own) == .waitForOwn)
        #expect(LinkRecovery.discovered(own, waitingFor: other, own: own) == .backToOwn)
        #expect(LinkRecovery.discovered(third, waitingFor: other, own: nil) == .tryOther)
    }

    @Test("藍牙關著時斷線只收拾，不能蓋成「連線中」")
    func disconnectWhileRadioIsOff() {
        #expect(LinkRecovery.afterDisconnect(poweredOn: false, willReconnect: true) == .cleanUp)
        #expect(LinkRecovery.afterDisconnect(poweredOn: true, willReconnect: true) == .reconnect)
        #expect(LinkRecovery.afterDisconnect(poweredOn: true, willReconnect: false) == .idle)
    }

    @Test("手機一直連著；手錶有指令在等就不放手")
    func idleOnlyWhenNothingWaits() {
        #expect(!LinkRecovery.shouldGoIdle(keepConnected: true, waiting: false))
        #expect(!LinkRecovery.shouldGoIdle(keepConnected: false, waiting: true))
        #expect(LinkRecovery.shouldGoIdle(keepConnected: false, waiting: false))
    }

    @Test("藍牙關著、沒權限馬上失敗；還不確定的要等")
    func blockedRadioFailsAtOnce() {
        #expect(LinkRecovery.failure(for: .poweredOff) == .bluetoothUnavailable)
        #expect(LinkRecovery.failure(for: .unsupported) == .bluetoothUnavailable)
        #expect(LinkRecovery.failure(for: .unauthorized) == .unauthorized)
        for state in [CBManagerState.unknown, .resetting, .poweredOn] {
            #expect(LinkRecovery.failure(for: state) == nil)
        }
        #expect(LinkRecovery.failure(for: nil) == nil)
    }

    @Test("找不到不能蓋掉已經確定的原因；Presence 沒開之後連 Mac 都連不到，才改成找不到")
    func emptyScanKeepsKnownReasons() {
        #expect(LinkRecovery.problemAfterEmptyScan(nil, backingOff: false) == .macNotFound)
        #expect(LinkRecovery.problemAfterEmptyScan(.notRecognized, backingOff: false) == .notRecognized)
        #expect(LinkRecovery.problemAfterEmptyScan(.presenceNotRunning, backingOff: true) == .presenceNotRunning)
        #expect(LinkRecovery.problemAfterEmptyScan(.presenceNotRunning, backingOff: false) == .macNotFound)
    }

    @Test("在場確認在 1.5 秒與 4 秒各重送一次，有回應就不送")
    func challengeResends() throws {
        let challenge = PresenceChallenge(issuedAt: now)
        #expect(challenge.nextResend(resent: 0, at: now, finished: false) == 1.5)
        let second = try #require(challenge.nextResend(resent: 1, at: now.addingTimeInterval(1.6), finished: false))
        #expect(abs(second - 2.4) < 0.001)
        #expect(challenge.nextResend(resent: 2, at: now.addingTimeInterval(5), finished: false) == nil)
        #expect(challenge.nextResend(resent: 0, at: now, finished: true) == nil)
    }
}

@Suite("連線紀錄檔")
struct LinkLogFileTests {
    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("link-log-\(UUID().uuidString).txt")
    }

    @Test("照順序寫、時間是呼叫當下的；flush 之後都在檔案裡")
    func writesInOrder() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = LinkLogFile(url: url)
        let date = Date(timeIntervalSince1970: 1_800_000_000.25)
        for index in 0..<50 { file.write("第 \(index) 行", at: date) }
        file.flush()
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 50)
        #expect(lines.enumerated().allSatisfy { $1.hasSuffix(" 第 \($0) 行") })
        let first = try #require(lines.first)
        #expect(first.wholeMatch(of: /\d\d-\d\d \d\d:\d\d:\d\d\.250 第 0 行/) != nil)
    }

    @Test("超過 200KB 就從頭開始")
    func startsOverWhenTooBig() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 65, count: 200_001).write(to: url)
        let file = LinkLogFile(url: url)
        file.write("新的")
        file.flush()
        #expect(try Data(contentsOf: url).count < 100)
    }
}
