import ActivityKit
import Foundation
import Observation
import PresenceLink
import UIKit
import UserNotifications
import WidgetKit

/// iPhone 端的核心：保存配對、維持與 Mac 的連線、發通知、把狀態同步給手錶並代手錶轉送指令。
/// App Intents 可能在 App 沒開的時候執行，所以用單一的 `shared`。
@Observable
final class RemoteModel {
    static let shared = RemoteModel()

    let link: LinkCentral
    private(set) var pairing: PairingInfo?
    private(set) var busy = false
    private(set) var lastError: String?
    /// 這次簡報是不是 iPhone 開始的：只有自己開始的才由自己結束（手錶或 Mac 開始的，離開簡報畫面時不去結束）。
    /// 存在 UserDefaults：送出「開始簡報」時就設好（不等回覆，Mac 做了但回覆逾時也算），結束成功才清掉，
    /// Mac 回報「沒有在簡報」時也清掉。結束失敗就留著，下次進簡報畫面、Mac 還在簡報時仍視為自己的。
    private static let startedHereKey = "presentationStartedHere"
    private var presentationStartedHere: Bool {
        get { UserDefaults.standard.bool(forKey: Self.startedHereKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.startedHereKey) }
    }
    /// 開始簡報的指令送出中：這段期間收到的舊狀態（還沒開始簡報）不要清掉旗標。
    @ObservationIgnored private var startingPresentation = false
    /// 簡報畫面開著。斷線再連上時，Mac 可能已經忘了（Presence 重開過、一開始就沒連上），要再告訴它一次。
    @ObservationIgnored private var presenterOpen = false
    @ObservationIgnored private var announceOnReconnect = false
    /// 這場簡報在別的地方結束了（在 Mac 上恢復、手錶結束、超過時間上限）。
    /// 簡報畫面還開著也不能再幫忙開始：那會讓 Mac 又好幾個小時不自動鎖定。再翻頁或重新打開畫面才算下一場。
    @ObservationIgnored private var endedElsewhere = false
    /// 斷線多久以內，手機在口袋裡也可以補報（Mac 上的 Presence 更新重開）。更久的話人多半已經走了。
    private static let announceMemory: TimeInterval = 120
    /// 投影現在應該是黑的。Mac 不回報這件事，只能自己記住：按「黑畫面」成功就換一次，其他翻頁成功就是已經恢復。
    /// 鎖定畫面、手錶按的也會經過這裡，所以 App 去過背景再回來仍然是對的。
    private(set) var blanked = false
    /// 斷線期間最多留一筆翻頁，見 `PresenterTurnGate`。所有翻頁的入口共用這一個。
    @ObservationIgnored private var turnGate = PresenterTurnGate()
    /// 「立即鎖定」按下去之後，按鈕上要顯示的樣子。
    private(set) var lockCard = LockCardState()
    @ObservationIgnored private var lockTask: Task<LockCardState.Phase, Never>?
    @ObservationIgnored private var lockWait: Task<Void, Never>?
    /// 宣傳影片的字幕與結尾畫面（只有開發版的示範腳本會設定）。
    private(set) var demoCaption: String?
    private(set) var demoEndCard = false
    /// 宣傳影片打開簡報畫面、翻頁（每加一就翻一頁的動畫）。
    private(set) var demoPresenter = false
    private(set) var demoTrackpad = false
    private(set) var demoSlideTick = 0

    @ObservationIgnored private let watch = WatchBridge()
    @ObservationIgnored private let noticeResponder = NoticeResponder()
    /// 簡報中的即時動態。App 被系統結束後再被叫醒時，接手還在顯示的那一個。
    /// 用到才問系統，不要拖慢打開 App。
    @ObservationIgnored private lazy var presenterActivity = Activity<PresenterAttributes>.activities.first

    /// 上次存給小工具的那份：剛打開 App、還沒連上時拿來顯示。
    @ObservationIgnored private var saved: SharedStatus?
    /// App 真的打開過了。手機重開機、還沒解鎖過的時候讀不到鑰匙圈，看起來就像沒有配對；
    /// 這時告訴手錶「沒有配對」，手錶會把金鑰刪掉。所以在背景被叫醒、又讀不到配對時，先不要告訴手錶與小工具。
    @ObservationIgnored private var pairingKnown = false
    @ObservationIgnored private var widgetRefresh = WidgetRefresh(stored: UserDefaults.standard.data(forKey: RemoteModel.widgetDrawnKey))
    private static let widgetDrawnKey = "widgetLastDrawn"
    @ObservationIgnored private var widgetRecheck: Task<Void, Never>?
    @ObservationIgnored private let widgetTime = BackgroundTime("小工具")

    /// 時間到了沒有人會通知畫面，所以換一個數字，讀到它的畫面就會重算（見 `watchClock`）。
    private var tick = 0
    @ObservationIgnored private var clock: (due: Date, task: Task<Void, Never>)?
    @ObservationIgnored private var foreground = false
    /// 這次從背景打開 App 的時間；在背景是 nil。拉下控制中心再回來不算重新打開。
    @ObservationIgnored private var activeSince: Date?
    @ObservationIgnored private var foregroundRefresh: Task<Void, Never>?
    /// 這次從什麼時候開始沒連著，用來判斷是不是只斷了一下。
    @ObservationIgnored private var droppedAt: Date?

    /// App 開著時收到的重要提醒（人不在時有人解鎖…）。這時系統不跳通知，由主畫面顯示，看過就 `dismissNotice()`。
    private(set) var notice: PhoneNotice?
    /// 確定不在通知中心裡的那幾種：不用每則狀態都請系統收一次。
    @ObservationIgnored private var clearedNotices: Set<PhoneNotice.ID> = []
    /// 從通知按「立即鎖定」成功後換成「Mac 已鎖定」的那一則；Mac 解鎖後就過時了。
    @ObservationIgnored private var lockedNotice: PhoneNotice.ID?
    /// 說過了、還沒解決的提醒（`PhoneNotice.Plan.told`）。存起來：App 在背景被系統結束再叫醒，也不要重講一次。
    private var toldNotice: String? {
        get { UserDefaults.standard.string(forKey: Self.toldNoticeKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.toldNoticeKey) }
    }
    private static let toldNoticeKey = "noticeTold"

    /// 這裡在 App 的第一格畫面之前跑，而且 `UIApplication` 還沒建好：只放第一格就要用的，其他排到後面。
    private init() {
        link = LinkCentral(deviceName: UIDevice.current.name, keepConnected: true, restoreIdentifier: "presence-remote")
        // 要最早：系統可能就是為了通知上的按鈕才啟動 App
        noticeResponder.register()
        #if DEBUG
        if Self.isDemo {
            startDemo()
            return
        }
        #endif
        pairing = PairingKeychain.load()
        saved = SharedStatusStore.load()
        link.pairing = pairing
        link.onStatus = { [weak self] status in self?.received(status) }
        link.onStateChange = { [weak self] state in self?.linkChanged(state) }
        watch.onCommand = { [weak self] command, request in
            guard let self else { return .failure(.notPaired) }
            return await relay(command, request: request)
        }
        ProStore.shared.onChange = { [weak self] _ in self?.syncWatch() }
        link.start()
        #if DEBUG
        // 測重連：`-PresenceLinkChaos 20` 每 20 秒自己斷線一次，看 link-log.txt 的「連回來了（斷了 x 秒）」
        let chaos = UserDefaults.standard.double(forKey: "PresenceLinkChaos")
        // `-PresenceLinkScanAfter 0.05`：待命連線等這麼久就改用搜尋，逼出「搜尋到再重連」那條路
        let scanAfter = UserDefaults.standard.double(forKey: "PresenceLinkScanAfter")
        if scanAfter > 0 { link.pendingBeforeScanForTest = scanAfter }
        if chaos > 0 {
            Task { [link] in
                while true {
                    try? await Task.sleep(for: .seconds(chaos))
                    link.dropLinkForTest()
                }
            }
        }
        #endif
        watch.activate()
        syncWatch()
        Task { publishWidgetStatus() }
    }

    /// Mac 送來一則狀態（主動推送或指令的回覆）。
    private func received(_ status: LinkStatus) {
        updateLockCard { $0.received(status) }
        if announceOnReconnect {
            announceOnReconnect = false
            // 鎖著的 Mac 不補：開始簡報會暫停自動解鎖，人回來反而解不開
            if status.presenter == .enabled, !status.locked, !startingPresentation {
                // 先記下正在開始，後面 `presentationChanged` 才不會把即時動態收掉：在背景收掉就開不回來了
                beginStartingPresentation()
                Task {
                    // Mac 可能已經先說在簡報了，`setPresentation` 就不會幫忙還原；不還原的話，之後結束了也不會收即時動態
                    defer { startingPresentation = false }
                    // 輪到這裡時畫面可能剛好關了
                    if presenterOpen { await setPresentation(true) }
                }
            }
        }
        syncWatch()
        publishWidgetStatus()
        presentationChanged(status)
        handleNotices(status)
        watchClock()
    }

    private func linkChanged(_ state: LinkCentral.State) {
        if state == .connected {
            // 只斷了一下，投影還是黑的；斷久了就不知道了
            let away = droppedAt.map { Date().timeIntervalSince($0) } ?? 0
            if away > Self.blankMemory { setBlanked(false) }
            droppedAt = nil
            announceOnReconnect = presenterOpen && !endedElsewhere && (foreground || away < Self.announceMemory)
        } else if droppedAt == nil {
            droppedAt = Date()
        }
        publishWidgetStatus()
        freshnessChanged()
        watchClock()
    }

    /// 跟 `LinkCentral.isRecovering` 一樣久：這段時間按鈕都還能按，畫面也沒有變。
    private static let blankMemory: TimeInterval = 4

    // MARK: - 畫面要顯示的狀態

    /// 狀態卡與暫停列顯示這個：這次還沒收到 Mac 的狀態時，是上次存的（`isSaved`）。
    /// 只能拿來顯示；能不能翻頁、打字一律看 `presenterReady`、`remoteInputReady`。
    var shown: SharedStatus.Shown {
        _ = tick
        return SharedStatus.toShow(live: link.status, liveUpdatedAt: link.lastUpdate, saved: saved, pairing: pairing, now: Date())
    }

    /// `shown` 是現在的樣子、上次的，還是從來沒收到過。只斷一下的時候仍然是 `.live`。
    var freshness: StatusFreshness {
        StatusFreshness.evaluate(shown, state: link.state, lostAt: link.lostAt, now: Date())
    }

    /// 連不上 Mac 時狀態卡換成這個；nil 就照平常的樣子。
    var connectionHint: ConnectionHint? {
        _ = tick
        return ConnectionHint.make(state: link.state, problem: link.problem,
                                   lostFor: lookingSince.map { Date().timeIntervalSince($0) })
    }

    /// 斷了很久才打開 App 時從打開那一刻算：這時才剛開始找，不要第一格就說找不到。
    private var lookingSince: Date? {
        guard let lostAt = link.lostAt, let activeSince else { return nil }
        return max(lostAt, activeSince)
    }

    /// 斷線滿幾秒、暫停到點都不會有人通知，排一個時間到了再算。
    private func watchClock() {
        let now = Date()
        let due = [StatusFreshness.graceEnds(lostAt: link.lostAt, now: now),
                   lookingSince?.addingTimeInterval(ConnectionHint.delay),
                   shown.status?.pausedUntil].compactMap(\.self).filter { $0 > now }.min()
        guard due != clock?.due else { return }
        clock?.task.cancel()
        clock = due.map { due in
            (due, Task { [weak self] in
                try? await Task.sleep(for: .seconds(due.timeIntervalSinceNow + 0.05))
                guard !Task.isCancelled, let self else { return }
                clock = nil
                tick += 1
                freshnessChanged()
                publishWidgetStatus()
                watchClock()
            })
        }
    }

    /// 手上的狀態可能從「現在的」變成「上次的」了。
    private func freshnessChanged() {
        guard link.state != .connected, freshness != .live else { return }
        // 「已鎖定」是斷線前的事，現在不知道了；狀態卡會寫上次的時間
        if lockCard.isLocked { updateLockCard { $0.reset() } }
        // 剛被系統叫醒、手上只有上次存的，也先等一下
        if StatusFreshness.graceEnds(lostAt: link.lostAt, now: Date()) == nil { markPresenterActivityOffline() }
    }

    // MARK: - 前景與背景

    /// App 到前景。scenePhase 與第一次顯示都會呼叫，只做一次。
    func becameActive() {
        guard !foreground else { return }
        foreground = true
        tick += 1
        #if DEBUG
        if Self.isDemo {
            activeSince = .distantPast
            return
        }
        #endif
        if activeSince == nil { activeSince = Date() }
        pairingKnown = true
        if pairing == nil {
            pairing = PairingKeychain.load()
            if pairing != nil {
                saved = SharedStatusStore.load()
                link.pairing = pairing
            }
            syncWatch()
            publishWidgetStatus()
        }
        // 打開 App 就是要用：還沒連上的話不要只等系統的待命連線，馬上搜尋 Mac
        link.refresh(eager: true)
        // 連著的話順便問一次：Mac 只在狀態改變時推送，電量與在座時間可能是幾小時前的。也等於檢查連線通不通。
        // 還沒連上就不用，打招呼的回覆就是最新的狀態
        foregroundRefresh?.cancel()
        foregroundRefresh = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshIfStale()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        watchClock()
    }

    private func refreshIfStale() async {
        guard link.state == .connected, link.lastUpdate.map({ Date().timeIntervalSince($0) > 5 }) ?? true else { return }
        await perform(.status, quiet: true)
    }

    /// 離開前景：拉下控制中心、來電，或正要進背景。
    func resignedActive() {
        foreground = false
        foregroundRefresh?.cancel()
        foregroundRefresh = nil
        // 手勢可能就這樣斷掉、不會有「放開」，不要留一個紅點在投影上
        endPointer()
    }

    func enteredBackground() {
        resignedActive()
        activeSince = nil
        link.enterBackground()
        // 沒鎖上的說明已經看過了，下次打開不要還在
        clearLockFailure()
    }

    // MARK: - 配對

    /// 掃到 QR code：回傳 false 表示不是 Presence 的配對碼。
    func pair(with text: String) -> Bool {
        guard let info = PairingInfo(qrString: text) else { return false }
        PairingKeychain.save(info)
        setPairing(info)
        // 配對成功才要通知權限：還沒配對時跳出來，使用者不知道通知是要做什麼
        Task { await Self.requestNotificationPermission() }
        return true
    }

    func unpair() {
        PairingKeychain.delete()
        setPairing(nil)
    }

    private func setPairing(_ info: PairingInfo?) {
        pairing = info
        link.pairing = info
        lastError = nil
        notice = nil
        toldNotice = nil
        updateLockCard { $0.reset() }
        syncWatch()
        publishWidgetStatus()
    }

    // MARK: - 手錶與小工具

    /// 還沒收到 Mac 的狀態時帶上次存的：手錶上還沒送到的那份，不要被空的蓋掉。
    func syncWatch() {
        guard pairing != nil || pairingKnown else { return }
        watch.sync(pairing: pairing, status: shown.status)
    }

    /// 小工具與控制中心只能讀 App 存下的狀態。要不要請系統重畫由 `WidgetRefresh` 決定（有次數限額）。
    /// `outOfTime`：背景時間快用完了，不能再等連回來。
    private func publishWidgetStatus(outOfTime: Bool = false) {
        guard pairing != nil || pairingKnown else { return }
        let now = Date()
        let shared = SharedStatus.toStore(live: link.status, liveUpdatedAt: link.lastUpdate, connected: link.state == .connected,
                                          saved: saved, pairing: pairing, now: now)
        SharedStatusStore.save(shared)
        saved = shared
        let plan = widgetRefresh.update(shared, at: now, outOfTime: outOfTime)
        if plan.timelines { WidgetCenter.shared.reloadAllTimelines() }
        if plan.controls { ControlCenter.shared.reloadAllControls() }
        if plan.timelines || plan.controls { UserDefaults.standard.set(widgetRefresh.stored, forKey: Self.widgetDrawnKey) }
        widgetRecheck?.cancel()
        widgetRecheck = nil
        guard let due = plan.recheckAt else {
            widgetTime.end()
            return
        }
        // 斷線後先等一下，連回來就不用重畫。App 在背景時多要一點時間，不然還沒等到就被暫停
        widgetTime.begin { [weak self] in self?.publishWidgetStatus(outOfTime: true) }
        widgetRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(due.timeIntervalSinceNow + 0.05))
            guard !Task.isCancelled else { return }
            self?.publishWidgetStatus()
        }
    }

    /// 代手錶送。編號沿用手錶的：手錶等不到回覆會自己再直接連 Mac 送一次，Mac 才認得出是同一件事。
    /// 回傳 nil 是斷線中已經有一筆翻頁在等，這一筆沒有送。
    private func relay(_ command: LinkCommand, request: LinkRequest?) async -> Result<LinkStatus, LinkCentral.Failure>? {
        // 手錶的簡報遙控也要 Pro（手錶畫面本來就擋，這裡再擋一次）
        if command.needsPro, await !ProStore.shared.checkPro() {
            guard var status = shown.status else { return .failure(.notPaired) }
            status.refusal = CommandRefusal.proRequired.rawValue
            return .success(status)
        }
        guard let timeout = RelayTiming.phoneRemaining(command, sentAt: request?.sentAt, now: Date()) else {
            LinkLog.write("[iPhone] 手錶的指令來得太晚，不送了")
            return .failure(.timeout)
        }
        if command.isSlideControl {
            return await turn(command, request: request, timeout: timeout)
        }
        return await perform(command, request: request, timeout: timeout, quiet: true)
    }

    // MARK: - 指令

    /// `quiet`：不是在畫面上按的（打開 App、下拉更新的狀態查詢，代手錶送，控制中心與捷徑），
    /// 不轉圈、失敗也不顯示錯誤；連不上由狀態卡表達。翻頁走 `turn`，鎖定走 `lock`，不要直接用這個送。
    @discardableResult
    func perform(_ command: LinkCommand, request: LinkRequest? = nil, timeout: TimeInterval = 10,
                 quiet: Bool = false) async -> Result<LinkStatus, LinkCentral.Failure> {
        if !quiet {
            busy = true
            clearLockFailure()
        }
        defer { if !quiet { busy = false } }
        let result = await link.send(command, request: request, timeout: timeout)
        if !quiet {
            switch result {
            case .success(let status): lastError = status.refusalMessage
            case .failure(let failure): lastError = failure.message
            }
        } else if case .success(let status) = result, status.refusal == nil {
            // 下拉更新成功：之前留下的紅字已經過時了
            lastError = nil
        }
        return result
    }

    /// 換畫面時清掉錯誤：錯誤只屬於發生它的那個畫面。
    func clearError() {
        lastError = nil
        clearLockFailure()
    }

    private func clearLockFailure() {
        if case .failed = lockCard.phase { updateLockCard { $0.reset() } }
    }

    // MARK: - 立即鎖定

    /// 主畫面、控制中心、小工具、捷徑按「立即鎖定」都走這裡：送出、等 Mac 真的鎖上，才回傳結果。
    /// 過程看 `lockCard`。人已經走遠時沒鎖上是最不能沉默的，App 不在前景就發一則通知。
    @discardableResult
    func lock() async -> LockCardState.Phase {
        let phase = await lockAndConfirm()
        if case .failed = phase, UIApplication.shared.applicationState != .active,
           let result = PhoneNotice.lockResult(phase, macName: macName) {
            post(result)
        }
        return phase
    }

    /// 通知上的「立即鎖定」：結果換掉同一則，成功也要說，因為按的人看不到 App 的畫面。
    fileprivate func lock(fromNotice id: String) async {
        let id = PhoneNotice.ID(rawValue: id) ?? .lockFailed
        let phase = await lockAndConfirm()
        guard let result = PhoneNotice.lockResult(phase, macName: macName, replacing: id) else { return }
        post(result)
        if case .locked = phase { lockedNotice = id }
    }

    var macName: String { pairing?.macName ?? shown.status?.macName ?? "Mac" }

    /// 已經有一次在等，就一起等那一次的結果。
    private func lockAndConfirm() async -> LockCardState.Phase {
        if let lockTask { return await lockTask.value }
        let task = Task {
            // 按完就把手機放進口袋：App 會被暫停，後面的確認就做不完
            let time = BackgroundTime("鎖定")
            time.begin()
            defer { time.end() }
            lastError = nil
            updateLockCard { $0.press(at: Date()) }
            let searching = Task {
                try? await Task.sleep(for: .seconds(LockCardState.searchingAfter + 0.05))
                if !Task.isCancelled { updateLockCard { _ = $0.poll(at: Date()) } }
            }
            let reply = await link.send(.lock)
            searching.cancel()
            updateLockCard { $0.replied(reply, at: Date()) }
            while let due = lockCard.nextPoll {
                // Mac 一說鎖上了就不等了（`updateLockCard`）
                let wait = Task { _ = try? await Task.sleep(for: .seconds(max(due.timeIntervalSinceNow, 0) + 0.02)) }
                lockWait = wait
                await wait.value
                var ask = false
                updateLockCard { ask = $0.poll(at: Date()) }
                guard ask else { continue }
                let answer = await link.send(.status, timeout: LockCardState.askTimeout)
                updateLockCard { $0.answered(answer) }
            }
            lockTask = nil
            return lockCard.phase
        }
        lockTask = task
        return await task.value
    }

    /// 每則狀態都會經過，沒有變就不要叫畫面重畫。
    private func updateLockCard(_ change: (inout LockCardState) -> Void) {
        var next = lockCard
        change(&next)
        if next != lockCard { lockCard = next }
        if !next.isBusy { lockWait?.cancel() }
    }

    // MARK: - 簡報遙控

    /// 沒有變就不要叫畫面重畫。
    private func setBlanked(_ value: Bool) {
        if blanked != value { blanked = value }
    }

    /// Mac 對簡報遙控的支援；nil 表示還沒收到狀態，或 Mac 上的 Presence 太舊。
    var presenterSupport: PresenterSupport? { link.status?.presenter }

    /// 翻頁按鈕能不能按。藍牙斷一下正在連回來時也算：按下的那一筆連回來就照做。
    var presenterReady: Bool {
        link.usable && (presenterSupport == .enabled || presenterSupport == .presenting)
    }

    enum TurnOutcome {
        case done
        /// 前一筆還在等 Mac（多半是斷線了）：這次沒有送。不要播成功的動畫，也不算失敗。
        case alreadyWaiting
        case failed
    }

    /// 簡報畫面上的翻頁等按鍵：不轉圈，做不成時把原因放在 `lastError`。
    @discardableResult
    func present(_ action: PresenterAction) async -> TurnOutcome {
        guard let ticket = beginTurn() else { return .alreadyWaiting }
        // 一開始 Mac 還沒允許、後來才打開：第一次翻頁時 Mac 才開始簡報，這也算 iPhone 開始的
        let starting = presenterSupport != .presenting
        if starting { beginStartingPresentation() }
        defer { if starting { startingPresentation = false } }
        let result = await sendTurn(.presenter(action), ticket: ticket)
        if case .success(let status) = result {
            // 有回覆而 Mac 沒開始簡報（例如還沒允許）：不是這裡開始的
            if starting, status.presenter != .presenting { presentationStartedHere = false }
            // 一開始 Mac 還沒允許、後來才打開：第一次翻頁時 Mac 會開始簡報，這裡補上鎖定畫面的按鈕
            if status.refusal == nil { startPresenterActivity() }
        }
        return finishTurn(result)
    }

    /// 跳到第幾頁（問答時常用）。
    @discardableResult
    func goToSlide(_ slide: Int) async -> TurnOutcome {
        guard let ticket = beginTurn() else { return .alreadyWaiting }
        return finishTurn(await sendTurn(.goToSlide(slide), ticket: ticket))
    }

    private func finishTurn(_ result: Result<LinkStatus, LinkCentral.Failure>) -> TurnOutcome {
        switch result {
        case .success(let status):
            lastError = status.refusalMessage
            return status.refusal == nil ? .done : .failed
        case .failure(let failure):
            lastError = failure.message
            return .failed
        }
    }

    /// 不是在簡報畫面上按的（鎖定畫面、動態島、捷徑、代手錶送）。nil 是前一筆還在等 Mac（多半是斷線了），這次沒有送。
    func turn(_ command: LinkCommand, request: LinkRequest? = nil,
              timeout: TimeInterval = PresenterTurnGate.expiry) async -> Result<LinkStatus, LinkCentral.Failure>? {
        guard let ticket = beginTurn() else { return nil }
        return await sendTurn(command, request: request, timeout: timeout, ticket: ticket)
    }

    private func beginTurn() -> PresenterTurnGate.Ticket? {
        let ticket = turnGate.begin(connected: link.state == .connected, at: Date())
        if ticket == nil { LinkLog.write("[iPhone] 前一筆翻頁還在等，這次不送") }
        return ticket
    }

    private func sendTurn(_ command: LinkCommand, request: LinkRequest? = nil, timeout: TimeInterval = PresenterTurnGate.expiry,
                          ticket: PresenterTurnGate.Ticket) async -> Result<LinkStatus, LinkCentral.Failure> {
        defer { turnGate.end(ticket) }
        let result = await link.send(command, request: request, timeout: timeout)
        if case .success(let status) = result, status.refusal == nil {
            // 翻頁、開始、結束都會讓簡報 App 離開黑畫面；沒做成的話投影沒有變
            setBlanked(command == .presenter(.blank) ? !blanked : false)
        }
        return result
    }

    /// 設定演講長度（nil 是不限）；`restart` 從現在重新計時。存在 Mac 上，手錶與鎖定畫面一起更新。
    func setPresentationTimer(minutes: Int?, restart: Bool = false) async {
        let start = restart ? Date() : link.status?.presentationStartedAt ?? Date()
        switch await link.send(.presentationTimer(startedAt: start, minutes: minutes)) {
        case .success(let status): lastError = status.refusalMessage
        case .failure(let failure): lastError = failure.message
        }
    }

    /// 開始或結束簡報：Mac 暫停或恢復自動鎖定，鎖定畫面顯示或收起翻頁按鈕。
    /// 結束時只結束自己開始的簡報（`presentationStartedHere`），而且不寫 `lastError`：畫面已經關了，錯誤會跑到主畫面。
    /// 回傳沒做成的原因；做成了，或沒有要做的事，是 nil。
    @discardableResult
    func setPresentation(_ active: Bool) async -> String? {
        presenterOpen = active
        endedElsewhere = false
        if !active {
            announceOnReconnect = false
            setBlanked(false)
            // 等它真的收起來：從動態島按「結束簡報」時 App 是被叫到背景執行的，動作一結束就會被暫停，
            // 不等的話即時動態還沒收掉、計時繼續跑
            await endPresenterActivity()
            // 手錶、Mac 開始的簡報就不去結束；沒在簡報時 Mac 的狀態已經把旗標清掉了
            guard presentationStartedHere else { return nil }
            switch await link.send(.presentation(active: false)) {
            case .success(let status):
                // 結束成功才清掉；失敗就留著，下次還能由這裡結束
                if status.refusal == nil { presentationStartedHere = false }
                return status.refusalMessage
            case .failure(let failure):
                return failure.message
            }
        }
        // Mac 已經在簡報時：旗標是 true 就是之前這裡開始、還沒結束成功的那一場，維持原樣
        let starting = presenterSupport != .presenting
        if starting { beginStartingPresentation() }
        defer { if starting { startingPresentation = false } }
        switch await link.send(.presentation(active: true)) {
        case .success(let status):
            lastError = status.refusalMessage
            if starting, status.presenter != .presenting { presentationStartedHere = false }
            if status.refusal == nil {
                startPresenterActivity()
            }
        case .failure(let failure):
            lastError = failure.message
        }
        return lastError
    }

    /// 送出開始簡報的指令前：先記下是這裡開始的（不等回覆）。
    private func beginStartingPresentation() {
        startingPresentation = true
        presentationStartedHere = true
    }

    private func startPresenterActivity() {
        guard presenterActivity == nil else { return }
        #if DEBUG
        // 截圖用的示範模式不開即時動態：模擬器第一次開會跳出通知權限的對話框蓋住畫面
        if Self.isDemo, !UserDefaults.standard.bool(forKey: "PresenceDemoActivity") { return }
        #endif
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            LinkLog.write("即時動態已關閉，鎖定畫面不會有翻頁按鈕")
            return
        }
        let attributes = PresenterAttributes(macName: pairing?.macName ?? "Mac")
        let state = PresenterAttributes.ContentState(startedAt: link.status?.presentationStartedAt ?? Date(),
                                                     endsAt: link.status?.presentationEndsAt, connected: true)
        do {
            presenterActivity = try Activity.request(attributes: attributes, content: .init(state: state, staleDate: state.endsAt))
            activityState = state
        } catch {
            LinkLog.write("無法顯示簡報的即時動態：\(error)")
        }
    }

    private func endPresenterActivity() async {
        presenterActivity = nil
        activityState = nil
        await Self.endPresenterActivities()
    }

    /// Activity 不是 Sendable：在同一個非隔離的函式裡取得並結束，不跨執行緒傳遞。
    nonisolated private static func endPresenterActivities() async {
        for activity in Activity<PresenterAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    nonisolated private static func updatePresenterActivities(_ state: PresenterAttributes.ContentState) async {
        for activity in Activity<PresenterAttributes>.activities {
            // 時間到的那一刻多半沒有新狀態會來，請系統自己重畫，鎖定畫面才會換成「超時」、改成往上數
            await activity.update(.init(state: state, staleDate: state.endsAt))
        }
    }

    /// 斷了一陣子還沒連回來：鎖定畫面與動態島也要看得出來，才不會一直按。只斷一下不更新，免得閃。
    private func markPresenterActivityOffline() {
        guard var state = activityState ?? presenterActivity?.content.state, state.connected != false else { return }
        state.connected = false
        activityState = state
        Task { await Self.updatePresenterActivities(state) }
    }

    /// 在鎖定畫面或動態島按了翻頁卻沒成功：那裡看不到錯誤訊息，改在標籤上說，才不會以為翻過去了。
    func markPresenterTurnFailed() {
        guard var state = activityState ?? presenterActivity?.content.state, state.turnFailed != true else { return }
        state.turnFailed = true
        activityState = state
        Task { await Self.updatePresenterActivities(state) }
    }

    // MARK: - 雷射筆與聚光燈

    /// Mac 會畫雷射筆（版本夠新、允許簡報遙控），而且連線找得到送位置的通道。
    /// 藍牙斷一下時維持不變，工具列與觸控區才不會整塊換掉又換回來。
    var pointerAvailable: Bool { link.status?.pointer == true && (link.canStreamPointer || link.isRecovering) }
    /// 手機上觸控區的寬高比：跟 Mac 上要畫的那個螢幕一樣。
    var pointerAspect: Double { link.status?.screenAspect ?? 16.0 / 9 }
    /// Mac 也會畫螢光筆（比雷射筆再新一版）。
    var highlighterAvailable: Bool { pointerAvailable && link.status?.highlighter == true }

    /// 螢光筆的筆畫號碼：手指每按下一次換一個。
    @ObservationIgnored private var pointerStroke: UInt8 = 0
    @ObservationIgnored private var pointerGate = PointerSendGate()
    @ObservationIgnored private var pointerLoop: Task<Void, Never>?
    @ObservationIgnored private var pointerEnding: Task<Void, Never>?

    /// 手指在觸控區上移動：記下最新位置，每 16 毫秒看一次要不要送（`PointerSendGate`）。沒送出去的下一輪就補。
    /// `began` 是手指剛按下：螢光筆換一個筆畫號碼。
    func movePointer(_ mode: PointerUpdate.Mode, x: Double, y: Double, began: Bool = false) {
        if began, mode == .highlighter { pointerStroke &+= 1 }
        // 又按下去了：上一次的「收起」不要再送，不然會把剛亮起來的光點收掉
        pointerEnding?.cancel()
        pointerEnding = nil
        pointerGate.move(to: PointerUpdate(mode: mode, x: x, y: y, stroke: pointerStroke))
        guard pointerLoop == nil else { return }
        pointerLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.sendLatestPointer()
                try? await Task.sleep(for: .seconds(PointerSendGate.interval))
            }
        }
    }

    private func sendLatestPointer() {
        guard let update = pointerGate.due(at: Date()), link.streamPointer(update) else { return }
        pointerGate.didSend(update)
    }

    /// 手指離開、手勢被打斷、觸控區不見了都要呼叫；沒有在指就什麼都不做，多叫幾次沒關係。
    func endPointer() {
        guard let loop = pointerLoop else { return }
        loop.cancel()
        pointerLoop = nil
        pointerEnding = Task { await finishPointer() }
    }

    /// 送完最後的位置，再收起紅點或聚光燈。藍牙忙、或剛好斷一下時等它好了再送；
    /// 等太久就算了，Mac 沒收到新的位置自己也會收起來。
    private func finishPointer() async {
        let giveUp = ContinuousClock.now + .seconds(4)
        func deliver(_ next: () -> PointerUpdate?) async -> Bool {
            while !Task.isCancelled, ContinuousClock.now < giveUp {
                guard let update = next() else { return true }
                if link.streamPointer(update) { return true }
                try? await Task.sleep(for: .seconds(PointerSendGate.interval))
            }
            return false
        }
        // 剛送過一筆的話，隔一下才問得到最後的位置
        try? await Task.sleep(for: .seconds(PointerSendGate.interval))
        guard await deliver({ pointerGate.due(at: Date()) }) else { return }
        pointerGate.reset()
        // 不等回覆的寫入可能掉，隔一下多送兩次
        for delay in [0, 80, 200] {
            try? await Task.sleep(for: .milliseconds(delay))
            guard await deliver({ PointerUpdate(mode: .hidden, x: 0, y: 0) }) else { return }
        }
    }

    // MARK: - 觸控板與鍵盤

    /// Mac 能不能被手機操作；nil 表示還沒收到狀態，或 Mac 上的 Presence 太舊。
    var remoteInputSupport: RemoteInputSupport? { link.status?.remoteInputSupport }

    /// 現在送的操作 Mac 會接受。藍牙斷一下正在連回來時也算：打的字留著，連回來再送，畫面不用閃一下「連不上」。
    var remoteInputReady: Bool {
        remoteInputSupport == .enabled && link.status?.locked == false
            && (link.canStreamInput || link.isRecovering || link.inputOnHold)
    }

    /// 打開或關掉觸控板畫面：Mac 調低藍牙延遲、暫停自動鎖定；關掉時放開按著的鍵。舊版 Mac 看不懂，不送。
    func setRemoteInput(_ active: Bool) async {
        guard remoteInputSupport != nil else { return }
        _ = await link.send(.remoteInput(active: active), timeout: 5)
    }

    /// 回傳 false 表示送不到 Mac。
    func sendInput(_ events: [InputEvent]) -> Bool {
        guard !events.isEmpty else { return true }
        return link.streamInput(events)
    }

    #if DEBUG
    /// 量藍牙的穩定表現：`-PresenceTrackpadDrive YES` 打開觸控板畫面後，用手指更新的速度（120Hz）送 4 秒圓形軌跡，
    /// 在 Mac 上看事件到達的間隔。手指操作太短，量不出來。
    func driveTrackpadForTest() async {
        try? await Task.sleep(for: .seconds(1.5))
        let start = Date()
        var angle = 0.0
        while Date().timeIntervalSince(start) < 4 {
            angle += 0.05
            link.streamInput([.move(dx: cos(angle) * 6, dy: sin(angle) * 6)])
            try? await Task.sleep(for: .seconds(1.0 / 120))
        }
    }
    #endif

    // MARK: - Mac 的音量

    /// Mac 的音量；Mac 太舊或沒允許簡報遙控時是 nil（不顯示音量）。
    var macVolume: MacVolume? { link.status?.volume }

    @ObservationIgnored private var volumeTarget: Double?
    @ObservationIgnored private var volumeLoop: Task<Void, Never>?

    /// 拖音量條時一直呼叫：同時只送一筆，前一筆有回覆了才送最新的值，拖得快也不會塞車。
    func setVolume(_ level: Double) {
        volumeTarget = level
        guard volumeLoop == nil else { return }
        volumeLoop = Task { [weak self] in
            while let self, let level = volumeTarget {
                volumeTarget = nil
                await changeVolume(.set(level))
            }
            self?.volumeLoop = nil
        }
    }

    @discardableResult
    func changeVolume(_ change: VolumeChange) async -> Bool {
        switch await link.send(.volume(change), timeout: 5) {
        case .success(let status):
            lastError = status.refusalMessage
            return status.refusal == nil
        case .failure(let failure):
            lastError = failure.message
            return false
        }
    }

    // MARK: - 簡報時間提醒

    @ObservationIgnored private var activityState: PresenterAttributes.ContentState?
    @ObservationIgnored private var scheduledEnd: Date?
    /// 上一則狀態裡 Mac 正在簡報：從「正在」變成「沒有」才是有人結束了。一開始就沒有，是還沒開始或 Mac 還沒允許。
    @ObservationIgnored private var presentationSeen = false
    private static let fiveMinutesID = "presence.presentation.five-minutes"
    private static let timeUpID = "presence.presentation.time-up"

    /// Mac 送來新的簡報狀態：更新鎖定畫面的倒數，重排「剩 5 分鐘」「時間到」的通知。
    /// App 在前景時系統不顯示通知（簡報畫面自己會震動）；手機鎖著時通知會轉到手錶，輕敲手腕。
    private func presentationChanged(_ status: LinkStatus) {
        let presenting = status.presenter == .presenting
        if presenting {
            endedElsewhere = false
        } else if !startingPresentation, presentationSeen {
            endedElsewhere = true
        }
        presentationSeen = presenting
        // Mac 沒有在簡報：不管是誰結束的，旗標都不再有意義（開始的指令送出中除外，那時收到的是舊狀態）
        if !presenting, !startingPresentation, presentationStartedHere { presentationStartedHere = false }
        if !presenting, !startingPresentation { setBlanked(false) }
        // 簡報在別的地方結束了（Mac 上恢復、手錶結束、超過時間上限）：即時動態跟著收起來，不然會一直計時
        if !presenting, !startingPresentation, presenterActivity != nil {
            Task { await endPresenterActivity() }
        }
        if presenting, presenterActivity != nil, let start = status.presentationStartedAt {
            let state = PresenterAttributes.ContentState(startedAt: start, endsAt: status.presentationEndsAt, connected: true)
            if state != activityState {
                activityState = state
                Task { await Self.updatePresenterActivities(state) }
            }
        }
        let endsAt = presenting ? status.presentationEndsAt : nil
        guard endsAt != scheduledEnd else { return }
        scheduledEnd = endsAt
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.fiveMinutesID, Self.timeUpID])
        guard let endsAt, let minutes = status.presentationMinutes else { return }
        func schedule(_ id: String, at date: Date, title: String, body: String) {
            let wait = date.timeIntervalSinceNow
            guard wait > 1 else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: id, content: content,
                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)))
        }
        if minutes > 5 {
            schedule(Self.fiveMinutesID, at: endsAt.addingTimeInterval(-300),
                     title: String(localized: "簡報剩 5 分鐘"), body: String(localized: "預定講 \(minutes) 分鐘。"))
        }
        schedule(Self.timeUpID, at: endsAt,
                 title: String(localized: "簡報時間到了"), body: String(localized: "已經講了 \(minutes) 分鐘。"))
    }

    // MARK: - 通知

    #if DEBUG
    /// App Store 截圖用：-PresenceDemo YES，-PresenceDemoState 選 near（預設）、locked、paused、onboarding、presenter、trackpad。
    ///
    /// 連線的樣子：recovering（剛斷線）、disconnected（找不到 Mac）、bluetoothOff、unauthorized、notRunning（Presence 沒開）、
    /// unpaired、notRecognized、clockSkew、lastKnown（剛打開 App，只有上次的狀態）。
    /// 要跟簡報或觸控板畫面一起看，用 -PresenceDemoState presenter 加 -PresenceDemoLink recovering。
    /// 鎖定按鈕：lockSending、lockSearching、lockFailed、lockUnsure，鎖好的是 locked。提醒：notice。
    static var isDemo: Bool { UserDefaults.standard.bool(forKey: "PresenceDemo") }

    private func startDemo() {
        let state = UserDefaults.standard.string(forKey: "PresenceDemoState") ?? "near"
        guard state != "onboarding" else { return }
        let demoPairing = PairingInfo(id: UUID(), macName: "MacBook Pro", key: Data(repeating: 7, count: 32))
        // 和真的 Mac 一樣送結構化狀態，畫面上的那一行由手機用自己的語言組
        var status = LinkStatus(macName: "MacBook Pro", presence: .near,
                                summary: String(localized: "Apple Watch 在附近 · -52 dBm"),
                                detail: StatusDetail(kind: .near, devices: ["Apple Watch"], rssi: -52),
                                locked: false, presenter: .enabled)
        status.mac = MacInfo(battery: 82, charging: false, deskSecondsToday: 3 * 3600 + 24 * 60,
                             lastLockedAt: Date().addingTimeInterval(-52 * 60), lastUnlockedAt: Date().addingTimeInterval(-48 * 60))
        switch state {
        case "locked":
            status.mac?.lastLockedAt = Date().addingTimeInterval(-4 * 60)
            status.presence = .away
            status.summary = String(localized: "Apple Watch 離開了")
            status.detail = StatusDetail(kind: .awayLost, devices: ["Apple Watch"])
            status.locked = true
        case "paused":
            status.presence = .paused
            status.summary = String(localized: "已暫停")
            status.detail = StatusDetail(kind: .paused, devices: ["Apple Watch"])
            status.pausedUntil = Date().addingTimeInterval(3600)
        case "presenter":
            // 講了 12 分半、預定 20 分鐘，Keynote 在最前面
            status.presenter = .presenting
            status.presentationStartedAt = Date().addingTimeInterval(-750)
            status.presentationMinutes = 20
            status.frontApp = "Keynote"
            status.frontAppPresents = true
            status.volume = MacVolume(level: 0.5, muted: false, adjustable: true)
            status.pointer = true
            status.highlighter = true
            status.screenAspect = 16.0 / 10
        case "trackpad":
            // -PresenceDemoTrackpad disabled|noAccessibility|outdated|locked：看不能操作時的畫面
            let block = UserDefaults.standard.string(forKey: "PresenceDemoTrackpad")
            status.remoteInput = block == "outdated" ? nil : RemoteInputSupport(rawValue: block ?? "")?.rawValue ?? RemoteInputSupport.enabled.rawValue
            status.locked = block == "locked"
            status.frontApp = "Safari"
        default:
            break
        }
        pairing = demoPairing
        link.startDemo(pairing: demoPairing, status: status)
        lockCard.received(status)
        demoLock(state, status: status)
        demoLink(UserDefaults.standard.string(forKey: "PresenceDemoLink") ?? state, pairing: demoPairing, status: status)
        if state == "script" { Task { await runDemoScript(start: status) } }
    }

    private func demoLock(_ state: String, status: LinkStatus) {
        let start = Date()
        switch state {
        case "lockSending":
            lockCard.press(at: start)
        case "lockSearching":
            lockCard.press(at: start)
            _ = lockCard.poll(at: start.addingTimeInterval(LockCardState.searchingAfter))
        case "lockFailed", "lockUnsure":
            // Mac 收到了，問了兩次都沒鎖上，或問不到
            lockCard.press(at: start)
            lockCard.replied(.success(status), at: start)
            while lockCard.isBusy, let due = lockCard.nextPoll {
                _ = lockCard.poll(at: due)
                lockCard.answered(state == "lockFailed" ? .success(status) : .failure(.timeout))
            }
        case "notice":
            var unlocked = status
            unlocked.event = .unlockedWhileAway
            unlocked.eventAt = start.addingTimeInterval(-40 * 60)
            notice = PhoneNotice.plan(for: unlocked, now: start).post.first
        default:
            break
        }
    }

    private func demoLink(_ state: String, pairing: PairingInfo, status: LinkStatus) {
        let minuteAgo = Date().addingTimeInterval(-60)
        switch state {
        case "recovering":
            // 「剛斷線」只算 3 秒，一直往後延才看得久
            Task {
                while true {
                    link.demoLink(.connecting, isRecovering: true, lostAt: Date())
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        case "disconnected": link.demoLink(.connecting, problem: .macNotFound, lostAt: minuteAgo)
        case "bluetoothOff": link.demoLink(.bluetoothOff, lostAt: minuteAgo)
        case "unauthorized": link.demoLink(.unauthorized, lostAt: minuteAgo)
        case "notRunning": link.demoLink(.connecting, problem: .presenceNotRunning, lostAt: minuteAgo)
        case "unpaired": link.demoLink(.idle, problem: .unpairedByMac)
        case "notRecognized": link.demoLink(.connecting, problem: .notRecognized, lostAt: minuteAgo)
        case "clockSkew": link.demoLink(.connecting, problem: .clockSkew, lostAt: minuteAgo)
        case "lastKnown":
            // 先用別的配對開始示範，再換成要顯示的：連線那邊會清掉狀態，跟冷啟動一樣只剩存檔
            link.startDemo(pairing: PairingInfo(id: UUID(), macName: pairing.macName, key: pairing.key), status: status)
            link.pairing = pairing
            link.demoLink(.connecting, lostAt: Date())
            lockCard.reset()
            saved = SharedStatus(macName: pairing.macName, status: status, connected: false,
                                 updatedAt: Date().addingTimeInterval(-40 * 60), pairingID: pairing.id)
        default: return
        }
        // 斷線後不知道鎖了沒，跟真的一樣回到平常的按鈕
        if state != "recovering", lockCard.isLocked { lockCard.reset() }
    }

    /// 宣傳影片：在座位 → 離開自動鎖定 → 回來自動解鎖 → 從 iPhone 鎖定 → 簡報遙控翻頁 → 結尾，約 26 秒。
    private func runDemoScript(start: LinkStatus) async {
        var status = start
        func step(_ caption: String, seconds: Double, _ change: (inout LinkStatus) -> Void = { _ in }) async {
            change(&status)
            status.sentAt = Date()
            link.updateDemo(status)
            updateLockCard { $0.received(status) }
            demoCaption = caption
            try? await Task.sleep(for: .seconds(seconds))
        }
        // 第一句字幕到結尾畫面固定 25.3 秒（scripts/app-preview.sh 依這個長度剪片）
        try? await Task.sleep(for: .seconds(1))
        await step(String(localized: "Presence 會知道\n你在不在座位上"), seconds: 3.5)
        await step(String(localized: "離開座位，Mac 自動鎖定"), seconds: 1.5) {
            $0.presence = .leaving
            $0.summary = String(localized: "Apple Watch 離開中…")
        }
        await step(String(localized: "離開座位，Mac 自動鎖定"), seconds: 2.5) {
            $0.presence = .away
            $0.summary = String(localized: "Apple Watch 離開了")
            $0.locked = true
        }
        await step(String(localized: "回來時，自動解鎖"), seconds: 3.5) {
            $0.presence = .near
            $0.summary = String(localized: "Apple Watch 在附近 · -55 dBm")
            $0.locked = false
        }
        await step(String(localized: "從 iPhone 一鍵鎖定"), seconds: 3.5) {
            $0.summary = String(localized: "已從 iPhone 鎖定")
            $0.locked = true
        }
        // Presence Pro：打開簡報畫面翻三頁
        await step(String(localized: "Presence Pro\n手機就是簡報筆"), seconds: 0) {
            $0.locked = false
            $0.presence = .paused
            $0.summary = String(localized: "簡報中")
            $0.presenter = .presenting
            $0.presentationStartedAt = Date().addingTimeInterval(-750)
            $0.presentationMinutes = 20
            $0.frontApp = "Keynote"
            $0.frontAppPresents = true
        }
        demoPresenter = true
        for _ in 0..<3 {
            try? await Task.sleep(for: .seconds(1.6))
            demoSlideTick += 1
        }
        try? await Task.sleep(for: .seconds(1))
        // 簡報畫面收起來之後才能打開下一個全螢幕畫面，不然會被系統略過
        demoPresenter = false
        status.remoteInput = RemoteInputSupport.enabled.rawValue
        await step(String(localized: "你的 iPhone\n就是觸控板和鍵盤"), seconds: 0.6)
        demoTrackpad = true
        try? await Task.sleep(for: .seconds(4.4))
        demoCaption = nil
        demoEndCard = true
    }
    #endif

    static func requestNotificationPermission() async {
        #if DEBUG
        if isDemo { return }
        #endif
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    /// Mac 每送來一則狀態都看一次：App 不在前景時發通知；過時的不管在不在前景都收掉。
    private func handleNotices(_ status: LinkStatus) {
        let plan = PhoneNotice.plan(for: status, told: toldNotice, now: Date())
        if plan.told != toldNotice { toldNotice = plan.told }
        var outdated = Set(plan.remove)
        if let id = lockedNotice {
            if status.locked {
                // 這一則現在寫的是「Mac 已鎖定」，不是原本那件事：Mac 還鎖著就留著，不然人才剛按完就不見了
                outdated.remove(id)
            } else {
                lockedNotice = nil
                outdated.insert(id)
            }
        }
        clearNotices(outdated)
        // 自己按的「立即鎖定」還在等結果：沒鎖上由那邊說，不要響兩次
        let post = plan.post.filter { $0.id != .lockFailed || lockTask == nil }
        if UIApplication.shared.applicationState == .active {
            if let important = post.last(where: \.sound) { notice = important }
        } else {
            post.forEach(self.post)
        }
    }

    /// 主畫面上的提醒看過了。
    func dismissNotice() {
        notice = nil
    }

    private func post(_ notice: PhoneNotice) {
        clearedNotices.remove(notice.id)
        if lockedNotice == notice.id { lockedNotice = nil }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = notice.sound ? .default : nil
        content.interruptionLevel = notice.sound ? .active : .passive
        if notice.offersLock { content.categoryIdentifier = PhoneNotice.lockCategory }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.id.rawValue, content: content, trigger: nil))
    }

    private func clearNotices(_ ids: Set<PhoneNotice.ID>) {
        if let id = notice?.id, ids.contains(id) { notice = nil }
        let shown = ids.subtracting(clearedNotices)
        guard !shown.isEmpty else { return }
        clearedNotices.formUnion(shown)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: shown.map(\.rawValue))
    }
}

/// 通知上的「立即鎖定」按鈕：不用打開 App、不用先解鎖手機。
private final class NoticeResponder: NSObject, UNUserNotificationCenterDelegate {
    func register() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let lock = UNNotificationAction(identifier: PhoneNotice.lockAction, title: PhoneNotice.lockActionTitle,
                                        icon: UNNotificationActionIcon(systemImageName: "lock.fill"))
        center.setNotificationCategories([UNNotificationCategory(identifier: PhoneNotice.lockCategory, actions: [lock],
                                                                 intentIdentifiers: [])])
    }

    /// 不要改成 async 版：Swift 會在背景執行緒回報做完，App 關著時點通知就閃退。
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let id = response.notification.request.identifier
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            if action == PhoneNotice.lockAction { await RemoteModel.shared.lock(fromNotice: id) }
            done()
        }
    }
}

/// 跟系統多要一點背景時間（約 30 秒）。做完要還，時間到了也要還，不然 App 會被系統結束。
private final class BackgroundTime {
    private let name: String
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        self.name = name
    }

    /// 已經要過、還沒還就不再要。`expired`：時間快用完了，把能做的先做完。
    func begin(expired: @escaping () -> Void = {}) {
        guard id == .invalid else { return }
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            expired()
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
