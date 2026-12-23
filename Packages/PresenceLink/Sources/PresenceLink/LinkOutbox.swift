import Foundation

/// `LinkOutbox` 需要連線做的事。抽成協定是為了測試：CoreBluetooth 的物件沒辦法自己建。
@MainActor
protocol LinkPort: AnyObject {
    /// 連著而且驗證過，可以寫指令。
    var isReady: Bool { get }
    /// 哪一輪驗證：斷線、重新查服務之後都會換一個數字。寫在前一輪的指令要重送。
    var round: Int { get }
    /// 這條連線已經為了「不通」重新查過一次服務，之後還沒有指令成功過。
    var relinked: Bool { get }
    /// 使用者在等：還沒連上就不要只等待命連線。
    func refresh()
    /// 回傳 false 是寫不出去（加密失敗），不是 Mac 沒收到。
    func write(_ request: LinkRequest) -> Bool
    /// 以下兩個呼叫完 `isReady` 一定是 false。
    func relink(reason: String)
    func dropLink(reason: String)
}

/// 正在送的指令：等連線、送出、等回覆，不通就照 `LinkSendPlan` 修好再送。
///
/// 不管重送幾次都是同一個編號，Mac 同一個編號只做一次。
///
/// 等多久都用 `ContinuousClock` 算，不用 `Date`：手機的時間往回調的話，指令會多等那麼久才結束。
@MainActor
final class LinkOutbox {
    struct Delivery {
        var result: Result<LinkStatus, LinkCentral.Failure>
        var attempts: Int
    }

    @MainActor
    private final class Item {
        var request: LinkRequest
        var attempts = 0
        /// 在幾輪連線上寫過。
        var links = 0
        var round: Int?
        var acked = false
        var error: WriteFailure?
        /// 上一次寫出去，或被確認的時間。
        var since = ContinuousClock.now
        var reply: LinkStatus?
        var failure: LinkCentral.Failure?
        private var waiter: CheckedContinuation<Void, Never>?
        private var timer: Task<Void, Never>?

        init(_ request: LinkRequest) { self.request = request }

        /// 沒有人在等也沒關係：等的那一邊每次醒來都會重看一遍現況，不會漏掉。
        func wake() {
            timer?.cancel()
            timer = nil
            waiter?.resume()
            waiter = nil
        }

        func wait(until deadline: ContinuousClock.Instant) async {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(deadline.seconds(since: .now), 0)))
                guard !Task.isCancelled else { return }
                self?.wake()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in self?.wake() }
            }
        }
    }

    weak var port: (any LinkPort)?
    private let timing: LinkSendPlan.Timing
    /// 照開始送的順序：連上後照這個順序叫醒，先按的先送（先「暫停」再「恢復」不能反過來）。
    private var items: [Item] = []

    init(timing: LinkSendPlan.Timing = .init()) {
        self.timing = timing
    }

    var isEmpty: Bool { items.isEmpty }
    /// 正在等的指令，照送出的順序。
    var waiting: [LinkCommand] { items.map(\.request.command) }

    func deliver(_ request: LinkRequest, timeout: TimeInterval) async -> Delivery {
        let item = Item(request)
        items.append(item)
        defer { items.removeAll { $0 === item } }
        let result = await run(item, until: .now + .seconds(timeout))
        return Delivery(result: result, attempts: item.attempts)
    }

    private func run(_ item: Item, until deadline: ContinuousClock.Instant) async -> Result<LinkStatus, LinkCentral.Failure> {
        while true {
            if let reply = item.reply { return .success(reply) }
            if let failure = item.failure { return .failure(failure) }
            let now = ContinuousClock.now
            guard let port, now < deadline, !Task.isCancelled else { return .failure(.timeout) }
            guard port.isReady else {
                // 送出後才斷的已經在重連了，不用再催
                if item.attempts == 0 { port.refresh() }
                await item.wait(until: deadline)
                continue
            }
            if item.round != port.round {
                // 時限剛好用完才連上：不要送了，送出去 Mac 會照做，這邊卻已經回報失敗
                guard deadline.seconds(since: now) > min(0.3, timing.reply / 2),
                      LinkSendPlan.maySend(item.request.command, afterLinks: item.links),
                      write(item, to: port) else { return .failure(.timeout) }
                item.links += 1
            }
            switch LinkSendPlan.next(acked: item.acked, elapsed: ContinuousClock.now.seconds(since: item.since), attempt: item.attempts,
                                     error: item.error, relinked: port.relinked, timing: timing) {
            case .wait(let seconds):
                let until = min(.now + .seconds(seconds), deadline)
                await item.wait(until: until)
                // 晚醒這麼多是 App 剛被系統暫停過：Mac 的回應可能就排在後面，再給一次時間，不要急著斷線
                if ContinuousClock.now.seconds(since: until) > 1 { item.since = .now }
            case .rewrite:
                guard write(item, to: port) else { return .failure(.timeout) }
            case .relink:
                port.relink(reason: item.error == nil ? "Mac 收到指令卻沒有回覆" : "指令沒有送到 Presence")
            case .disconnect:
                port.dropLink(reason: item.acked || item.error != nil ? "重新查過服務還是不通" : "Mac 一直沒有收下指令")
            case .askStatus:
                item.request = LinkRequest(.status)
                item.attempts = 0
                item.links = 0
                item.round = nil
            case .giveUp:
                // 打過招呼卻不收指令：可能是 Mac 解除了配對、時間差太多。再打一次招呼就知道原因，
                // 不然畫面會一直是「已連線」，每按一次都說 Mac 不接受
                if item.error != .rejected(.undecodable), !port.relinked { port.relink(reason: "Mac 不收指令") }
                return .failure(.rejected)
            }
        }
    }

    private func write(_ item: Item, to port: any LinkPort) -> Bool {
        item.attempts += 1
        item.round = port.round
        item.acked = false
        item.error = nil
        item.since = .now
        return port.write(item.request)
    }

    // MARK: - 連線那邊發生的事

    /// 收到回覆。回傳有沒有人在等它。
    @discardableResult
    func received(_ status: LinkStatus, replyTo id: UUID) -> Bool {
        let waiting = items.filter { $0.request.id == id }
        for item in waiting {
            item.reply = status
            item.wake()
        }
        return !waiting.isEmpty
    }

    /// 系統回報一筆寫入的結果。`round` 是寫的時候那一輪：前一輪晚到的不算。
    func written(_ id: UUID, round: Int, failure: WriteFailure?) {
        for item in items where item.request.id == id && item.round == round {
            if let failure {
                item.error = failure
            } else {
                item.acked = true
                item.since = .now
            }
            item.wake()
        }
    }

    /// 連上而且驗證過了：照順序叫醒。
    func linkReady() {
        items.forEach { $0.wake() }
    }

    /// 不會自己連回來了（藍牙關掉、解除配對、手錶用完就斷）：不要讓它們等到時限。
    func fail(_ failure: LinkCentral.Failure) {
        // 已經有原因的不蓋掉：先發生的那個才是真正的原因
        for item in items where item.failure == nil {
            item.failure = failure
            item.wake()
        }
    }
}

private extension ContinuousClock.Instant {
    func seconds(since other: Self) -> TimeInterval {
        (self - other) / .seconds(1)
    }
}
