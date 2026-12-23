import Observation
import PresenceLink
import StoreKit
import SwiftUI
import WatchConnectivity
import WatchKit
import WidgetKit

@main
struct WatchApp: App {
    @State private var model = WatchModel.shared

    var body: some Scene {
        WindowGroup {
            WatchRootView(model: model)
        }
    }
}

private struct WatchRootView: View {
    let model: WatchModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            WatchControlView(model: model)
        }
        // 掛在最外層：打開著簡報頁時抬起手腕也要更新
        .onChange(of: scenePhase, initial: true) { _, phase in model.sceneChanged(to: phase) }
    }
}

/// 手錶端：配對與狀態由 iPhone 同步過來。
///
/// 送指令時優先經由 iPhone 轉送（iPhone 平常一直連著 Mac，而 Mac 同時只接受一台連線）；
/// iPhone 不在身邊或沒回應時，才直接用藍牙連 Mac，用完就斷，把連線讓回給 iPhone。
@Observable
final class WatchModel: NSObject {
    static let shared = WatchModel()

    private(set) var pairing: PairingInfo?
    private(set) var status: LinkStatus?
    /// 上次確定 `status` 正確的時間：問到的當下，或 Mac 送出那則狀態的時間（不是手錶收到的時間）。
    private(set) var lastUpdate: Date?
    /// `status` 這次確認過，可以當成現在的樣子；否則變淡、寫上時刻。
    /// 手錶平常不連著 Mac，不能像 iPhone 用連線狀態判斷（`StatusFreshness` 會一直說是舊的）。
    private(set) var isCurrent = false
    /// 「鎖定」按鈕走到哪一步。
    private(set) var lock = LockCardState()
    /// 送出中的暫停或恢復。
    private(set) var sending: LinkCommand?
    private(set) var failure: WatchFailure?
    /// 前一次翻頁還在等 Mac：先不接受下一次（見 `turnPage`）。
    private(set) var turnIsSlow = false

    /// iPhone 同步過來的 Presence Pro 狀態（存起來，手錶 App 重開也記得）。沒收到過是 nil。
    private(set) var phonePro = UserDefaults.standard.object(forKey: "proFromPhone") as? Bool
    /// 手錶自己向 App Store 查到的 Presence Pro（同一個 App 紀錄，iPhone 上買的手錶也查得到）。還沒查完是 nil。
    private(set) var ownPro: Bool?
    /// 能不能用簡報遙控。
    var isPro: Bool { Self.debugPro ?? (phonePro == true || ownPro == true) }

    /// 開發用：`-PresencePro YES|NO` 強制 Pro（跟 iPhone 一樣，帶過一次就記住）。
    /// 測試用的沙盒訂閱過期後，手錶會跟著 iPhone 變成沒有 Pro，測不了簡報遙控。
    private static let debugPro: Bool? = {
        #if DEBUG
        if UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["PresencePro"] != nil {
            UserDefaults.standard.set(UserDefaults.standard.bool(forKey: "PresencePro"), forKey: "PresenceProDebug")
        }
        if UserDefaults.standard.object(forKey: "PresenceProDebug") != nil { return UserDefaults.standard.bool(forKey: "PresenceProDebug") }
        #endif
        return nil
    }()

    /// 這次簡報是不是手錶開始的：只有自己開始的，離開簡報頁時才結束（iPhone 正在進行的簡報不要被手錶關掉）。
    /// 存在 UserDefaults：送出開始的指令時就設好（不等回覆，Mac 做了但回覆逾時也算），結束成功才清掉，
    /// 收到「沒有在簡報」的狀態時也清掉。結束失敗就留著，下次進簡報頁、Mac 還在簡報時仍視為自己的。
    private static let startedHereKey = "watchPresentationStartedHere"
    private var presentationStartedHere: Bool {
        get { UserDefaults.standard.bool(forKey: Self.startedHereKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.startedHereKey) }
    }
    /// 可能讓 Mac 開始簡報的指令送出中：這段期間收到的舊狀態（還沒開始簡報）不要清掉旗標。
    @ObservationIgnored private var startingPresentation = false

    @ObservationIgnored private let link = LinkCentral(deviceName: "Apple Watch", keepConnected: false)
    @ObservationIgnored private var isActive = false
    /// 上次打開 App 或抬起手腕的時間。
    @ObservationIgnored private var wokeAt = Date()
    @ObservationIgnored private var failedAt = Date.distantPast
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var lockPoll: Task<Void, Never>?
    /// 還沒收到回覆的翻頁。
    @ObservationIgnored private var waitingTurns: Set<UUID> = []
    #if DEBUG
    @ObservationIgnored private var demo = false
    #endif

    /// 這麼久以內的狀態還算新的，錯誤也留這麼久。
    private static let freshFor: TimeInterval = 60

    override private init() {
        super.init()
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "PresenceDemo") {
            startDemo()
            return
        }
        #endif
        Task { await checkOwnPurchases() }
        pairing = PairingKeychain.load()
        link.pairing = pairing
        link.onStatus = { [weak self] status in self?.take(status, answered: true) }
        // 第一格就有上次的狀態（變淡、寫上時刻），不要先看到「還沒連上」
        if let pairing, let saved = SharedStatusStore.load(), saved.belongs(to: pairing), saved.status != nil {
            status = saved.status
            lastUpdate = saved.updatedAt
        }
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    private func checkOwnPurchases() async {
        var purchases: [ProPurchase] = []
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement else { continue }
            purchases.append(ProPurchase(productID: transaction.productID, expirationDate: transaction.expirationDate,
                                         revocationDate: transaction.revocationDate, isUpgraded: transaction.isUpgraded))
        }
        ownPro = ProAccess.isActive(purchases)
    }

    // MARK: - 給主畫面

    var home: WatchHome {
        WatchHome(shared: shownStatus, lock: lock, sending: sending, failure: failure,
                  showsProBadge: ProAccess.showsBadge(loaded: ownPro != nil || Self.debugPro != nil, isPro: isPro, lastKnownPro: phonePro))
    }

    /// 要顯示的狀態。暫停在這之間到期的話，換成恢復後的樣子；沒有確認過的，`connected` 是 false。
    private var shownStatus: SharedStatus {
        let now = Date()
        let held = SharedStatus(macName: pairing?.macName, status: status, connected: isCurrent,
                                updatedAt: lastUpdate ?? now, pairingID: pairing?.id)
        guard !isCurrent else { return held.at(now) }
        let shown = SharedStatus.toShow(live: nil, liveUpdatedAt: nil, saved: held, pairing: pairing, now: now)
        return SharedStatus(macName: held.macName, status: shown.status, connected: false,
                            updatedAt: shown.updatedAt ?? now, pairingID: held.pairingID)
    }

    // MARK: - 打開與抬起手腕

    func sceneChanged(to phase: ScenePhase) {
        isActive = phase == .active
        switch phase {
        case .active:
            #if DEBUG
            if demo { return }
            #endif
            wokeAt = Date()
            // 舊的先變淡，問到了再亮起來。一分鐘以內的照常顯示，不要每次抬手都閃一下
            if let lastUpdate, wokeAt.timeIntervalSince(lastUpdate) >= Self.freshFor { isCurrent = false }
            if wokeAt.timeIntervalSince(failedAt) >= Self.freshFor { clearError() }
            pollLock()
            Task { await refreshIfStale() }
        case .background:
            // 快被系統暫停了，還沒寫完的紀錄現在寫完
            LinkLog.flush()
        default:
            break
        }
    }

    /// 悄悄問一次現在的狀態：剛更新過就不用。問不到，手上的就只能當成上次的。
    private func refreshIfStale() async {
        guard pairing != nil, !refreshing,
              WatchSync.needsRefresh(lastUpdate: isCurrent ? lastUpdate : nil, now: Date()) else { return }
        refreshing = true
        defer { refreshing = false }
        let before = lastUpdate
        let answered = await perform(.status, quiet: true)
        // 等的時候 iPhone 可能剛好同步了新的過來，那就不算舊
        if !answered, lastUpdate == before { isCurrent = false }
    }

    /// 抬起手腕時 iPhone 還沒接上，現在接上了：剛才沒問到的再問一次。
    fileprivate func phoneBecameReachable() {
        guard isActive, !isCurrent else { return }
        Task { await refreshIfStale() }
    }

    // MARK: - 按鈕

    /// 按下當下就震，等到結果再震一次（`updateLock`）。
    func pressLock() {
        guard !lock.isBusy else { return }
        clearError()
        play(.click)
        updateLock { $0.press(at: Date()) }
        pollLock()
        Task {
            let result = await deliver(LinkRequest(.lock))
            let reason: WatchFailure? = if case .failure(let failure) = result { WatchFailure(failure, problem: link.problem) } else { nil }
            // 先給按鈕，再更新狀態：回覆是鎖上之前寫的，按鈕要接著等 Mac 說鎖上了
            updateLock(reason: reason) { $0.replied(result, at: Date()) }
            if case .success(let status) = result { take(status, answered: true) }
            pollLock()
        }
    }

    /// 暫停或恢復。
    func press(_ command: LinkCommand) {
        guard sending == nil else { return }
        clearError()
        play(.click)
        sending = command
        Task {
            let done = await perform(command)
            sending = nil
            play(done ? .success : .failure)
        }
    }

    /// 「鎖定」按鈕的狀態都從這裡改：等到結果的那一刻震一下。在別的地方鎖上的只換樣子，不震。
    private func updateLock(reason: WatchFailure? = nil, _ change: (inout LockCardState) -> Void) {
        var next = lock
        change(&next)
        guard next != lock else { return }
        let waiting = lock.isBusy
        lock = next
        if case .failed(let why) = next.phase {
            show(WatchFailure(lock: why, reason: reason))
            play(.failure)
        } else if next.isLocked {
            failure = nil
            if waiting { play(.success) }
        }
    }

    /// 到了時間就問 Mac 鎖上了沒（`LockCardState.nextPoll`）。同時只有一個在跑。
    private func pollLock() {
        guard lockPoll == nil, lock.isBusy else { return }
        lockPoll = Task {
            defer { lockPoll = nil }
            while let due = lock.nextPoll {
                try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow)))
                // 手腕放下後連不到 iPhone，問了只會得到「不確定」。先停著，抬起來再接著問
                guard isActive else { return }
                var asking = false
                updateLock { asking = $0.poll(at: Date()) }
                guard asking else { continue }
                let answer = await ask()
                updateLock { $0.answered(answer) }
                if case .success(let status) = answer { take(status, answered: true) }
            }
        }
    }

    /// 換頁、再按一次時清掉錯誤：主畫面與簡報頁不要看到對方的錯誤。
    func clearError() {
        failure = nil
        if case .failed = lock.phase { lock.reset() }
    }

    private func show(_ failure: WatchFailure?) {
        self.failure = failure
        if failure != nil { failedAt = Date() }
    }

    func play(_ haptic: WKHapticType) {
        WKInterfaceDevice.current().play(haptic)
    }

    // MARK: - 送指令

    /// `quiet`：背景更新，失敗也不顯示錯誤，保留手上的狀態。回傳 Mac 有沒有做成。
    /// `showsError` 是 false：照樣送（也會直接連 Mac），只是不留錯誤，例如離開簡報頁時結束簡報，錯誤會跑到主畫面。
    @discardableResult
    func perform(_ command: LinkCommand, quiet: Bool = false, showsError: Bool = true) async -> Bool {
        switch await deliver(LinkRequest(command), quiet: quiet) {
        case .success(let status):
            take(status, answered: true)
            if quiet {
                // 連得上了，「找不到 Mac」就不用再留著；沒鎖上的還是要說
                if case .failed = lock.phase {} else { failure = nil }
            } else if showsError {
                show(status.refusalMessage.map { WatchFailure(title: $0) })
            }
            // 收到回覆但 Mac 拒絕（例如沒允許簡報遙控）也算失敗
            return status.refusal == nil
        case .failure(let failure):
            if showsError, !quiet { show(WatchFailure(failure, problem: link.problem)) }
            return false
        }
    }

    /// 先請 iPhone 代送，送不到才自己連 Mac。不管走哪條路、走了幾條，都是同一個 `request`：編號一樣，Mac 只會做一次。
    private func deliver(_ request: LinkRequest, quiet: Bool = false) async -> Result<LinkStatus, LinkCentral.Failure> {
        guard pairing != nil else { return .failure(.notPaired) }
        #if DEBUG
        if demo {
            try? await Task.sleep(for: .milliseconds(600))
            return await link.send(request.command, request: request)
        }
        #endif
        // 剛才自己連過、還沒放手：Mac 接的是手錶，iPhone 這時連不上 Mac，問它只是白等
        if !quiet, link.state == .connected {
            let result = await sendDirectly(request)
            if case .success = result { return result }
            // 翻頁晚好幾秒才翻，比沒翻更糟
            guard !request.command.isSlideControl, case .status(let status) = await sendThroughPhone(request) else { return result }
            return .success(status)
        }
        switch await sendThroughPhone(request) {
        case .status(let status): return .success(status)
        case .alreadyWaiting: return .failure(.timeout)
        case .unavailable: break
        }
        // 背景更新不值得直接連 Mac：耗手錶的電，也會佔用 Mac 的連線
        if quiet { return .failure(.timeout) }
        return await sendDirectly(request)
    }

    private func sendDirectly(_ request: LinkRequest) async -> Result<LinkStatus, LinkCentral.Failure> {
        let result = await link.send(request.command, request: request, timeout: RelayTiming.watchDirect(request.command))
        if case .failure(let failure) = result {
            LinkLog.write("[手錶] 直接連線失敗：\(failure)")
        } else {
            LinkLog.write("[手錶] 直接連線成功")
        }
        return result
    }

    private enum PhoneReply {
        case status(LinkStatus)
        /// iPhone 斷線中，前一筆翻頁還在等連回來，所以沒有送這一筆。不要改走自己的藍牙：連回來時會連翻兩頁。
        case alreadyWaiting
        /// iPhone 不在、沒回應、送不到 Mac。
        case unavailable
    }

    /// 經由 iPhone 轉送。
    /// `wait` 不給就照 `RelayTiming`：iPhone 一定比手錶早放棄，不會手錶改走直接連線了，iPhone 才送到。
    private func sendThroughPhone(_ request: LinkRequest, wait: TimeInterval? = nil) async -> PhoneReply {
        let command = request.command
        guard await phoneIsReachable() else {
            LinkLog.write("[手錶] \(command)：連不到 iPhone（啟用=\(WCSession.default.activationState.rawValue)）")
            return .unavailable
        }
        // 「command」是給還沒更新的 iPhone App 看的，它不認得「request」
        guard let data = try? WatchMessage.encode(request), let plain = try? WatchMessage.encode(command) else { return .unavailable }
        let limit = wait ?? RelayTiming.watchWait(command)
        let reply: [String: Any]? = await withCheckedContinuation { continuation in
            let once = Once(continuation)
            // WatchConnectivity 在背景執行緒呼叫這兩個回呼。不標 @Sendable 的話，Swift 6 會把它們當成
            // 主執行緒的程式，執行時檢查失敗就中止 App（2026-10-14 手錶 App 一打開就閃退）。
            WCSession.default.sendMessage(["request": data, "command": plain],
                                          replyHandler: { @Sendable reply in once.resume(reply) },
                                          errorHandler: { @Sendable _ in once.resume(nil) })
            Task {
                try? await Task.sleep(for: .seconds(limit))
                once.resume(nil)
            }
        }
        if let data = reply?["status"] as? Data, let status = try? WatchMessage.decode(LinkStatus.self, from: data) {
            LinkLog.write("[手錶] \(command)：經由 iPhone 成功")
            return .status(status)
        }
        LinkLog.write("[手錶] \(command)：iPhone 回覆 \(reply?["error"] as? String ?? (reply == nil ? "沒有回覆或逾時" : "格式不對"))")
        return reply?["waiting"] as? Bool == true ? .alreadyWaiting : .unavailable
    }

    /// 剛打開 App、剛抬起手腕時，跟 iPhone 的即時連線要一下子才建立。先等一等，不要馬上改走直接連線：
    /// iPhone 連著 Mac 時，手錶自己連要十幾秒，還可能連不上。
    private func phoneIsReachable() async -> Bool {
        let session = WCSession.default
        while !session.isReachable, Date().timeIntervalSince(wokeAt) < 2 {
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { break }
        }
        return session.activationState == .activated && session.isReachable
    }

    /// 問 Mac 鎖上了沒：走剛才送成的那條路。
    private func ask() async -> Result<LinkStatus, LinkCentral.Failure> {
        if link.state == .connected { return await link.send(.status, timeout: LockCardState.askTimeout) }
        guard case .status(let status) = await sendThroughPhone(LinkRequest(.status), wait: LockCardState.askTimeout) else { return .failure(.timeout) }
        return .success(status)
    }

    // MARK: - 簡報

    /// 送出可能讓 Mac 開始簡報的指令（開始簡報；Mac 還沒在簡報時的翻頁，一開始沒允許、後來才打開時會由第一次翻頁開始）。
    /// Mac 還沒在簡報時，送出前就記下是手錶開始的；Mac 已經在簡報就維持原樣（旗標是 true 表示之前手錶開始、還沒結束成功）。
    @discardableResult
    func performStartingPresentation(_ command: LinkCommand) async -> Bool {
        let starting = status?.presenter != .presenting
        if starting {
            startingPresentation = true
            presentationStartedHere = true
        }
        defer { if starting { startingPresentation = false } }
        let before = lastUpdate
        let done = await perform(command)
        // 有收到回覆而 Mac 沒開始簡報（例如還沒允許）：不是手錶開始的。沒回覆（逾時）就留著，Mac 可能已經做了
        if starting, lastUpdate != before, status?.presenter != .presenting { presentationStartedHere = false }
        return done
    }

    /// 離開簡報頁：手錶開始的才結束，結束成功才清掉旗標。錯誤不顯示（會跑到主畫面）。
    func endPresentationIfMine() async {
        guard presentationStartedHere else { return }
        if await perform(.presentation(active: false), showsError: false) { presentationStartedHere = false }
    }

    /// 收到 Mac 的狀態：沒有在簡報，旗標就不再有意義（開始的指令送出中除外，那時收到的可能是舊狀態）。
    private func noteStatus(_ status: LinkStatus) {
        if status.presenter != .presenting, !startingPresentation, presentationStartedHere { presentationStartedHere = false }
    }

    /// 平常 0.2～0.5 秒就有回覆；超過這麼久多半是沒連上。
    private static let slowTurnAfter: TimeInterval = 0.8

    /// 翻頁：按下當下就震，沒翻成再震一次不一樣的。
    ///
    /// 沒連上時，人按了沒反應會再按；每一次都留著等，連上的那一刻就連翻好幾頁。所以有一次等太久，後面的先不接受，
    /// 回傳 false。順順地連按不受影響。手機端用 `PresenterTurnGate`；手錶有兩條路、最久等 7 秒，比它的 3.5 秒長，不能直接用。
    func turnPage(_ action: PresenterAction) -> Bool {
        guard !turnIsSlow else { return false }
        play(.click)
        let turn = UUID()
        waitingTurns.insert(turn)
        Task {
            try? await Task.sleep(for: .seconds(Self.slowTurnAfter))
            if waitingTurns.contains(turn) { turnIsSlow = true }
        }
        Task {
            // 一開始 Mac 還沒允許、後來才打開：第一次翻頁時 Mac 才開始簡報，這也算手錶開始的
            let done = await performStartingPresentation(.presenter(action))
            waitingTurns.remove(turn)
            if waitingTurns.isEmpty { turnIsSlow = false }
            if !done { play(.failure) }
        }
        return true
    }

    @ObservationIgnored private var volumeTarget: Double?
    @ObservationIgnored private var volumeLoop: Task<Void, Never>?

    /// 轉錶冠調 Mac 的音量時一直呼叫：同時只送一筆，前一筆有回覆了才送最新的值。
    func setVolume(_ level: Double) {
        volumeTarget = level
        guard volumeLoop == nil else { return }
        volumeLoop = Task { [weak self] in
            while let self, let level = volumeTarget {
                volumeTarget = nil
                if await !perform(.volume(.set(level))) { play(.failure) }
            }
            self?.volumeLoop = nil
        }
    }

    // MARK: - 收到狀態

    /// 採用一則狀態。`answered`：Mac 剛回的，手上的一定是現在的樣子；iPhone 同步過來的可能是系統留著的、幾小時前的。
    private func take(_ incoming: LinkStatus, answered: Bool) {
        let now = Date()
        let held = WatchSync.receive(incoming, held: status, heldUpdate: lastUpdate, now: now)
        if answered {
            lastUpdate = now
            isCurrent = true
        }
        // 比手上的舊：兩條路送來的先後會顛倒，「鎖上了」可能比鎖定指令的回覆先到
        guard held.applied else { return }
        status = held.status
        if !answered {
            lastUpdate = held.lastUpdate
            isCurrent = held.lastUpdate.map { now.timeIntervalSince($0) < Self.freshFor } ?? false
        }
        noteStatus(incoming)
        // 舊的狀態不能讓按鈕寫「已鎖定」
        if isCurrent { updateLock { $0.received(incoming) } }
        publishWidgetStatus()
    }

    /// 換了 Mac 或取消配對：上一台的狀態不能留著，它的時間也不能拿來跟新的比。
    private func forgetStatus() {
        status = nil
        lastUpdate = nil
        isCurrent = false
        failure = nil
        lock.reset()
    }

    private static let widgetDrawnKey = "watchWidgetDrawnAt"

    /// 錶面複雜功能只能讀 App 存下的狀態；顯示的內容變了才請系統重畫。
    /// 內容沒變時最多一小時重畫一次：錶面過 3 小時會自己標成舊的，中間有確認過就要往後延。
    private func publishWidgetStatus() {
        let now = Date()
        let shared = SharedStatus.toStore(live: status, liveUpdatedAt: lastUpdate, connected: status != nil, saved: nil,
                                          pairing: pairing, now: now)
        let drawnAt = UserDefaults.standard.double(forKey: Self.widgetDrawnKey)
        guard SharedStatusStore.save(shared) || now.timeIntervalSince1970 - drawnAt >= 3600 else { return }
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.widgetDrawnKey)
        WidgetCenter.shared.reloadAllTimelines()
    }

    fileprivate func receive(context: [String: Any]) {
        if let data = context["pairing"] as? Data, let info = try? JSONDecoder().decode(PairingInfo.self, from: data) {
            if info != pairing {
                PairingKeychain.save(info)
                pairing = info
                link.pairing = info
                forgetStatus()
            }
        } else if context["pairing"] == nil, pairing != nil {
            // iPhone 取消了配對
            PairingKeychain.delete()
            pairing = nil
            link.pairing = nil
            forgetStatus()
        }
        if pairing != nil, let data = context["status"] as? Data, let status = try? WatchMessage.decode(LinkStatus.self, from: data) {
            take(status, answered: false)
        }
        if let pro = context["pro"] as? Bool, pro != phonePro {
            LinkLog.write("[手錶] iPhone 說 Pro=\(pro)")
            phonePro = pro
            UserDefaults.standard.set(pro, forKey: "proFromPhone")
        }
        publishWidgetStatus()
        // 剛配對好、還沒有狀態：不用等下次抬手
        if status == nil, isActive { Task { await refreshIfStale() } }
    }

    // MARK: - 示範

    #if DEBUG
    /// 截圖、看版面用：`-PresenceDemo YES`，不連 iPhone 也不連藍牙，按鈕會動。
    /// `-PresenceDemoState near|locked|paused|sending|failed|stale|none|presenter` 直接看那個狀態。
    private func startDemo() {
        demo = true
        let pairing = PairingInfo(id: UUID(), macName: "MacBook Pro", key: Data(repeating: 7, count: 32))
        var status = LinkStatus(macName: "MacBook Pro", presence: .near, summary: String(localized: "Apple Watch 在附近 · -52 dBm"),
                                detail: StatusDetail(kind: .near, devices: ["Apple Watch"], rssi: -52), locked: false)
        let state = UserDefaults.standard.string(forKey: "PresenceDemoState") ?? "near"
        let now = Date()
        lastUpdate = now
        isCurrent = true
        switch state {
        case "locked":
            status.locked = true
            status.mac = MacInfo(lastLockedAt: now.addingTimeInterval(-180))
            lock.received(status)
        case "paused":
            status.presence = .paused
            status.detail = StatusDetail(kind: .paused, devices: ["Apple Watch"])
            status.pausedUntil = now.addingTimeInterval(900)
        case "sending":
            // 只有樣子，不會等到結果
            lock.press(at: now)
        case "failed":
            show(WatchFailure(lock: .notSent(""), reason: WatchFailure(.timeout, problem: nil)))
        case "stale":
            lastUpdate = now.addingTimeInterval(-7200)
            isCurrent = false
        case "presenter":
            // 講了 12 分半、預定 20 分鐘，Keynote 在最前面
            status.presenter = .presenting
            status.presentationStartedAt = now.addingTimeInterval(-750)
            status.presentationMinutes = 20
            status.frontApp = "Keynote"
            status.frontAppPresents = true
            status.volume = MacVolume(level: 0.5, muted: false, adjustable: true)
        default:
            break
        }
        self.pairing = pairing
        self.status = state == "none" ? nil : status
        if state == "none" { isCurrent = false }
        link.startDemo(pairing: pairing, status: status)
        ownPro = UserDefaults.standard.object(forKey: "PresencePro") == nil || UserDefaults.standard.bool(forKey: "PresencePro")
        phonePro = ownPro
    }
    #endif
}

/// continuation 只能 resume 一次：iPhone 回覆、錯誤、逾時三者先到先用。
/// 不屬於主執行緒：WatchConnectivity 從背景執行緒呼叫 `resume`，用鎖保護。
nonisolated private final class Once: @unchecked Sendable {
    private var continuation: CheckedContinuation<[String: Any]?, Never>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<[String: Any]?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: [String: Any]?) {
        nonisolated(unsafe) let value = value
        let pending = lock.withLock { () -> CheckedContinuation<[String: Any]?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

extension WatchModel: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        nonisolated(unsafe) let context = session.receivedApplicationContext
        // 空的是從來沒收到過（手錶 App 剛重裝，鑰匙圈裡的配對還在），不是解除配對：
        // 照樣處理會把還能用的配對刪掉，要等 iPhone 再送一次才能用
        guard !context.isEmpty else { return }
        Task { @MainActor in self.receive(context: context) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        nonisolated(unsafe) let context = applicationContext
        Task { @MainActor in self.receive(context: context) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.phoneBecameReachable() }
    }
}

struct WatchControlView: View {
    let model: WatchModel
    @State private var showingPresenter = false

    var body: some View {
        if model.pairing == nil {
            VStack(spacing: 8) {
                Image(systemName: "iphone.and.arrow.forward").font(.title)
                Text.keepingWords(String(localized: "請先在 iPhone 配對 Mac"))
                    .multilineTextAlignment(.center)
                    .font(.footnote)
            }
        } else {
            WatchHomeView(home: model.home) { action in
                switch action {
                case .lock: model.pressLock()
                case .present: showingPresenter = true
                case .send(let command): model.press(command)
                }
            }
            .navigationTitle(model.pairing?.macName ?? "Presence")
            // 名稱放在時間旁邊，把第一屏讓給狀態與按鈕
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showingPresenter) {
                if model.isPro { WatchPresenterView(model: model) } else { WatchProView() }
            }
            #if DEBUG
            .onAppear {
                if UserDefaults.standard.string(forKey: "PresenceDemoState") == "presenter" { showingPresenter = true }
            }
            #endif
        }
    }
}

/// 沒有 Presence Pro 時，簡報按鈕打開這頁：手錶上不賣，請到 iPhone 升級。
private struct WatchProView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Palette.leaving)
                Text("Presence Pro").font(.headline)
                Text.keepingWords(String(localized: "手錶翻頁需要 Presence Pro"))
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                Text.keepingWords(String(localized: "在 iPhone 升級後自動開通"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .navigationTitle("簡報")
    }
}

/// 手錶上的簡報遙控：點按、轉數位錶冠，或用雙指互點（Series 9、Ultra 2 以後）翻到下一頁。按下就震，沒翻成會再震一次不一樣的。
/// 打開時 Mac 暫停自動鎖定，離開這頁就恢復。計時跟 iPhone 設的演講長度同步，剩 5 分鐘、時間到時震動。
struct WatchPresenterView: View {
    let model: WatchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openedAt = Date()
    @State private var crown = 0.0
    @State private var crownStep = 0
    @State private var nextPresses = 0
    /// 錶冠：第一頁翻頁，第二頁調音量。換頁時把錶冠交給那一頁。
    @FocusState private var crownOwner: Int?
    /// 截圖用：-PresenceDemoPage 1 直接打開第二頁。
    @State private var page = UserDefaults.standard.integer(forKey: "PresenceDemoPage")

    var body: some View {
        let status = model.status
        let presenting = status?.presenter == .presenting
        let endsAt = presenting ? status?.presentationEndsAt : nil
        // 第一頁只放翻頁；第二頁直接就是 Mac 的音量（2026-10-17 使用者說主畫面太擠，
        // 第二頁只放一顆「音量」按鈕又太空）。舊版 Mac 沒有音量就只有一頁
        TabView(selection: $page) {
            slidesPage(status)
                .focusable()
                .focused($crownOwner, equals: 0)
                .digitalCrownRotation($crown, from: -10_000, through: 10_000, by: 1, sensitivity: .low,
                                      isContinuous: false, isHapticFeedbackEnabled: true)
                // 錶冠在這一頁只拿來翻頁，不用顯示捲動的指示條
                .digitalCrownAccessory(.hidden)
                .tag(0)
            if status?.volume != nil {
                WatchVolumeView(model: model)
                    .focused($crownOwner, equals: 1)
                    .tag(1)
            }
        }
        .tabViewStyle(.page)
        .onAppear { crownOwner = page }
        .onChange(of: page) { _, page in crownOwner = page }
        .onChange(of: crown) { _, value in
            // 轉超過幾格才翻一頁，免得碰到錶冠就翻
            let step = Int((value / 4).rounded(.towardZero))
            guard step != crownStep else { return }
            send(step > crownStep ? .next : .previous)
            crownStep = step
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                WatchClock(start: presenting ? status?.presentationStartedAt ?? openedAt : openedAt,
                           minutes: presenting ? status?.presentationMinutes : nil)
            }
        }
        .onAppear { model.clearError() }
        // 只有手錶開始的簡報，離開這頁時才結束（見 `WatchModel.performStartingPresentation`）
        .task { await model.performStartingPresentation(.presentation(active: true)) }
        // 剩 5 分鐘、時間到時輕敲手腕（手錶 App 開著時；手機鎖著時 iPhone 的通知也會轉到手錶）
        .task(id: endsAt) {
            guard let endsAt else { return }
            for offset in [-300.0, 0] {
                let wait = endsAt.addingTimeInterval(offset).timeIntervalSinceNow
                guard wait > 0 else { continue }
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
                model.play(.notification)
            }
        }
        .onDisappear {
            model.clearError()
            // 不是手錶開始的（iPhone、Mac 開始的），就不去結束
            Task { await model.endPresentationIfMine() }
        }
    }

    /// 第一頁：大大的「下一頁」，下面一條「上一頁」，跟 iPhone 的簡報畫面一樣。
    private func slidesPage(_ status: LinkStatus?) -> some View {
        VStack(spacing: 6) {
            if let notice = model.failure?.title ?? wrongApp(status) {
                Label { Text.keepingWords(notice) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption2)
                    .foregroundStyle(Palette.warn)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.appear)
            }

            Button { send(.next) } label: {
                VStack(spacing: 2) {
                    ZStack {
                        // 等太久還沒翻成：箭頭換成轉圈，這時再按也不會多翻（`WatchModel.turnPage`）
                        if model.turnIsSlow {
                            ProgressView().tint(.black).transition(.opacity)
                        } else {
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 40, weight: .bold))
                                .symbolEffect(.wiggle.forward, value: nextPresses)
                                .transition(.opacity)
                        }
                    }
                    .frame(height: 48)
                    Text("下一頁").font(.headline)
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(Palette.stageGradient)
                }
                .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
            .buttonStyle(WatchPressStyle())
            .handGestureShortcut(.primaryAction)

            Button { send(.previous) } label: {
                Label("上一頁", systemImage: "chevron.backward")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Palette.card, in: .capsule)
                    .contentShape(Capsule())
            }
            .buttonStyle(WatchPressStyle())
        }
        .padding(.horizontal, 2)
        // 下面留給頁面的小圓點
        .padding(.bottom, 14)
        .ignoresSafeArea(edges: .bottom)
        .animation(Motion.quick, value: model.failure?.title ?? wrongApp(status))
        .animation(Motion.quick, value: model.turnIsSlow)
    }

    /// Mac 最前面不是簡報 App 時提醒：翻頁的按鍵會送到那裡。
    private func wrongApp(_ status: LinkStatus?) -> String? {
        guard status?.frontAppPresents == false, let app = status?.frontApp else { return nil }
        return String(localized: "翻頁會送到「\(app)」")
    }

    private func send(_ action: PresenterAction) {
        guard model.turnPage(action) else { return }
        if action == .next, !reduceMotion { nextPresses += 1 }
    }
}

/// 簡報畫面的第二頁：Mac 的音量。轉錶冠調大小聲（一格跟 Mac 鍵盤的音量鍵一樣），點按鈕靜音。
private struct WatchVolumeView: View {
    let model: WatchModel
    @State private var level: Double
    /// 最後一次轉錶冠的時間：轉的時候 Mac 回報的舊音量不要把畫面拉回去。
    @State private var turnedAt = Date.distantPast
    /// 照 Mac 回報的音量更新畫面時，不要再送回 Mac。
    @State private var syncing = false

    init(model: WatchModel) {
        self.model = model
        _level = State(initialValue: model.status?.volume?.level ?? 0.5)
    }

    var body: some View {
        let volume = model.status?.volume
        let muted = volume?.muted == true
        VStack(spacing: 4) {
            Text("Mac 的音量")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if volume?.adjustable == false {
                Text.keepingWords(String(localized: "這個聲音輸出不能調音量"))
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: muted || level == 0 ? "speaker.slash.fill" : "speaker.wave.3.fill", variableValue: level)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .contentTransition(.symbolEffect(.replace))
                    Text(level, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(muted ? .secondary : .primary)
                }
                ProgressView(value: level)
                    .tint(Palette.accent)
                    .opacity(muted ? 0.45 : 1)
                Text("轉錶冠調整")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button {
                model.play(.click)
                Task { if await !model.perform(.volume(.mute(!muted))) { model.play(.failure) } }
            } label: {
                Label(muted ? "取消靜音" : "靜音", systemImage: muted ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Palette.card, in: .capsule)
                    .contentShape(Capsule())
            }
            .buttonStyle(WatchPressStyle())
        }
        .padding(.horizontal, 4)
        // 下面留給頁面的小圓點
        .padding(.bottom, 14)
        .ignoresSafeArea(edges: .bottom)
        .focusable()
        .digitalCrownRotation($level, from: 0, through: 1, by: 1.0 / 16, sensitivity: .low,
                              isContinuous: false, isHapticFeedbackEnabled: true)
        .digitalCrownAccessory(.hidden)
        .onChange(of: level) { _, value in
            if syncing {
                syncing = false
                return
            }
            turnedAt = Date()
            model.setVolume(value)
        }
        // 在 Mac 上按音量鍵、或從 iPhone 調：畫面跟著變
        .onChange(of: volume?.level) { _, value in
            guard let value, abs(value - level) > 0.01, Date().timeIntervalSince(turnedAt) > 1.5 else { return }
            syncing = true
            level = value
        }
        .animation(Motion.quick, value: level)
    }
}

/// 有設演講長度就倒數（剩 5 分鐘變赭黃、超時變磚紅），沒設就顯示講了多久。
private struct WatchClock: View {
    let start: Date
    let minutes: Int?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = minutes.map { start.addingTimeInterval(TimeInterval($0 * 60)).timeIntervalSince(context.date) }
            let seconds = Int((remaining.map(abs) ?? context.date.timeIntervalSince(start)).rounded(.down))
            let text = (remaining.map { $0 < 0 } == true ? "+" : "") + String(format: "%d:%02d", seconds / 60, seconds % 60)
            Text(text)
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(remaining.map { $0 < 0 ? Palette.error : $0 <= 300 ? Palette.warn : .white } ?? .white)
        }
    }
}
