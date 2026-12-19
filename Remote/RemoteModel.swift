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
    /// 宣傳影片的字幕與結尾畫面（只有開發版的示範腳本會設定）。
    private(set) var demoCaption: String?
    private(set) var demoEndCard = false
    /// 宣傳影片打開簡報畫面、翻頁（每加一就翻一頁的動畫）。
    private(set) var demoPresenter = false
    private(set) var demoTrackpad = false
    private(set) var demoSlideTick = 0

    @ObservationIgnored private let watch = WatchBridge()
    /// 簡報中的即時動態。App 被系統結束後再被叫醒時，接手還在顯示的那一個。
    @ObservationIgnored private var presenterActivity = Activity<PresenterAttributes>.activities.first

    private init() {
        link = LinkCentral(deviceName: UIDevice.current.name, keepConnected: true, restoreIdentifier: "presence-remote")
        #if DEBUG
        if Self.isDemo {
            startDemo()
            return
        }
        #endif
        pairing = PairingKeychain.load()
        link.pairing = pairing
        link.onEvent = { status in Self.notify(status) }
        link.onStatus = { [weak self] status in
            self?.watch.sync(pairing: self?.pairing, status: status)
            self?.publishWidgetStatus()
            self?.presentationChanged(status)
        }
        link.onStateChange = { [weak self] _ in self?.publishWidgetStatus() }
        watch.onCommand = { [weak self] command in
            guard let self else { return .failure(.notPaired) }
            // 手錶的簡報遙控也要 Pro（手錶畫面本來就擋，這裡再擋一次）
            if command.needsPro, await !ProStore.shared.checkPro() {
                guard var status = link.status else { return .failure(.notPaired) }
                status.refusal = CommandRefusal.proRequired.rawValue
                return .success(status)
            }
            return await perform(command)
        }
        ProStore.shared.onChange = { [weak self] _ in self?.watch.sync(pairing: self?.pairing, status: nil) }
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
        watch.sync(pairing: pairing, status: nil)
        publishWidgetStatus()
    }

    /// 掃到 QR code：回傳 false 表示不是 Presence 的配對碼。
    func pair(with text: String) -> Bool {
        guard let info = PairingInfo(qrString: text) else { return false }
        PairingKeychain.save(info)
        pairing = info
        link.pairing = info
        watch.sync(pairing: info, status: nil)
        lastError = nil
        publishWidgetStatus()
        // 配對成功才要通知權限：還沒配對時跳出來，使用者不知道通知是要做什麼
        Task { await Self.requestNotificationPermission() }
        return true
    }

    func unpair() {
        PairingKeychain.delete()
        pairing = nil
        link.pairing = nil
        watch.sync(pairing: nil, status: nil)
        publishWidgetStatus()
    }

    /// 小工具與控制中心只能讀 App 存下的狀態；顯示的內容變了才請系統重畫（有次數限額）。
    private func publishWidgetStatus() {
        let shared = SharedStatus(macName: pairing?.macName, status: pairing == nil ? nil : link.status,
                                  connected: link.state == .connected)
        guard SharedStatusStore.save(shared) else { return }
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
    }

    /// `quiet`：背景更新（打開 App、下拉更新的狀態查詢），不轉圈、失敗也不顯示錯誤；連不上由狀態卡的連線標籤表達。
    @discardableResult
    func perform(_ command: LinkCommand, quiet: Bool = false) async -> Result<LinkStatus, LinkCentral.Failure> {
        if !quiet { busy = true }
        defer { if !quiet { busy = false } }
        let result = await link.send(command)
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
    }

    // MARK: - 簡報遙控

    /// Mac 對簡報遙控的支援；nil 表示還沒收到狀態，或 Mac 上的 Presence 太舊。
    var presenterSupport: PresenterSupport? { link.status?.presenter }

    /// 翻頁等按鍵：不轉圈，做不成時把原因放在 `lastError`。
    @discardableResult
    func present(_ action: PresenterAction) async -> Bool {
        // 一開始 Mac 還沒允許、後來才打開：第一次翻頁時 Mac 才開始簡報，這也算 iPhone 開始的
        let starting = presenterSupport != .presenting
        if starting { beginStartingPresentation() }
        defer { if starting { startingPresentation = false } }
        switch await link.send(.presenter(action), timeout: 5) {
        case .success(let status):
            lastError = status.refusalMessage
            // 有回覆而 Mac 沒開始簡報（例如還沒允許）：不是這裡開始的
            if starting, status.presenter != .presenting { presentationStartedHere = false }
            // 一開始 Mac 還沒允許、後來才打開：第一次翻頁時 Mac 會開始簡報，這裡補上鎖定畫面的按鈕
            if status.refusal == nil { startPresenterActivity() }
            return status.refusal == nil
        case .failure(let failure):
            lastError = failure.message
            return false
        }
    }

    /// 跳到第幾頁（問答時常用）。
    @discardableResult
    func goToSlide(_ slide: Int) async -> Bool {
        switch await link.send(.goToSlide(slide), timeout: 5) {
        case .success(let status):
            lastError = status.refusalMessage
            return status.refusal == nil
        case .failure(let failure):
            lastError = failure.message
            return false
        }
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
    /// 結束時只結束自己開始的簡報（`presentationStartedHere`），而且不寫錯誤：畫面已經關了，錯誤會跑到主畫面。
    func setPresentation(_ active: Bool) async {
        if !active {
            // 等它真的收起來：從動態島按「結束簡報」時 App 是被叫到背景執行的，動作一結束就會被暫停，
            // 不等的話即時動態還沒收掉、計時繼續跑
            await endPresenterActivity()
            // 手錶、Mac 開始的簡報就不去結束；沒在簡報時 Mac 的狀態已經把旗標清掉了
            guard presentationStartedHere else { return }
            // 結束成功才清掉；失敗就留著，下次還能由這裡結束
            if case .success(let status) = await link.send(.presentation(active: false)), status.refusal == nil {
                presentationStartedHere = false
            }
            return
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
                                                     endsAt: link.status?.presentationEndsAt)
        do {
            presenterActivity = try Activity.request(attributes: attributes, content: .init(state: state, staleDate: nil))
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
            await activity.update(.init(state: state, staleDate: nil))
        }
    }

    // MARK: - 雷射筆與聚光燈

    /// Mac 會畫雷射筆（版本夠新、允許簡報遙控），而且連線找得到送位置的通道。
    var pointerAvailable: Bool { link.status?.pointer == true && link.canStreamPointer }
    /// 手機上觸控區的寬高比：跟 Mac 上要畫的那個螢幕一樣。
    var pointerAspect: Double { link.status?.screenAspect ?? 16.0 / 9 }
    /// Mac 也會畫螢光筆（比雷射筆再新一版）。
    var highlighterAvailable: Bool { pointerAvailable && link.status?.highlighter == true }

    @ObservationIgnored private var pointerLatest: PointerUpdate?
    /// 螢光筆的筆畫號碼：手指每按下一次換一個。
    @ObservationIgnored private var pointerStroke: UInt8 = 0
    @ObservationIgnored private var pointerSent: (update: PointerUpdate, at: Date)?
    @ObservationIgnored private var pointerLoop: Task<Void, Never>?

    /// 手指在觸控區上移動：記下最新位置，每 33 毫秒送一次最新的（手指停著不動也每秒送一次，Mac 才不會收起）。
    /// 螢光筆每 16 毫秒送一次：線是照收到的點連起來的，點太疏，快速畫圈會變成多邊形。
    /// `began` 是手指剛按下：螢光筆換一個筆畫號碼。
    func movePointer(_ mode: PointerUpdate.Mode, x: Double, y: Double, began: Bool = false) {
        if began, mode == .highlighter { pointerStroke &+= 1 }
        pointerLatest = PointerUpdate(mode: mode, x: x, y: y, stroke: pointerStroke)
        guard pointerLoop == nil else { return }
        pointerLoop = Task { [weak self] in
            while !Task.isCancelled {
                self?.sendLatestPointer()
                let interval = self?.pointerLatest?.mode == .highlighter ? 16 : 33
                try? await Task.sleep(for: .milliseconds(interval))
            }
        }
    }

    private func sendLatestPointer() {
        guard let latest = pointerLatest else { return }
        let now = Date()
        if let sent = pointerSent, sent.update.mode == latest.mode, sent.update.x == latest.x, sent.update.y == latest.y,
           sent.update.stroke == latest.stroke, now.timeIntervalSince(sent.at) < 1 { return }
        let update = PointerUpdate(mode: latest.mode, x: latest.x, y: latest.y, stroke: latest.stroke, sentAt: now)
        link.streamPointer(update)
        pointerSent = (update, now)
    }

    /// 手指離開：收起紅點或聚光燈。不等回覆的寫入可能掉，隔一下多送兩次。
    func endPointer() {
        pointerLoop?.cancel()
        pointerLoop = nil
        pointerLatest = nil
        pointerSent = nil
        Task {
            for delay in [0, 80, 200] {
                try? await Task.sleep(for: .milliseconds(delay))
                link.streamPointer(PointerUpdate(mode: .hidden, x: 0, y: 0))
            }
        }
    }

    // MARK: - 觸控板與鍵盤

    /// Mac 能不能被手機操作；nil 表示還沒收到狀態，或 Mac 上的 Presence 太舊。
    var remoteInputSupport: RemoteInputSupport? { link.status?.remoteInputSupport }

    /// 現在送的操作 Mac 會接受。藍牙斷一下正在連回來時也算：打的字留著，連回來再送，畫面不用閃一下「連不上」。
    var remoteInputReady: Bool {
        remoteInputSupport == .enabled && link.status?.locked == false && (link.canStreamInput || link.inputOnHold)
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
    private static let fiveMinutesID = "presence.presentation.five-minutes"
    private static let timeUpID = "presence.presentation.time-up"

    /// Mac 送來新的簡報狀態：更新鎖定畫面的倒數，重排「剩 5 分鐘」「時間到」的通知。
    /// App 在前景時系統不顯示通知（簡報畫面自己會震動）；手機鎖著時通知會轉到手錶，輕敲手腕。
    private func presentationChanged(_ status: LinkStatus) {
        let presenting = status.presenter == .presenting
        // Mac 沒有在簡報：不管是誰結束的，旗標都不再有意義（開始的指令送出中除外，那時收到的是舊狀態）
        if !presenting, !startingPresentation, presentationStartedHere { presentationStartedHere = false }
        // 簡報在別的地方結束了（Mac 上恢復、手錶結束、超過時間上限）：即時動態跟著收起來，不然會一直計時
        if !presenting, !startingPresentation, presenterActivity != nil {
            Task { await endPresenterActivity() }
        }
        if presenting, presenterActivity != nil, let start = status.presentationStartedAt {
            let state = PresenterAttributes.ContentState(startedAt: start, endsAt: status.presentationEndsAt)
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
    /// App Store 截圖用：-PresenceDemo YES，-PresenceDemoState 選 near（預設）、locked、paused、onboarding、presenter。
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
        if state == "script" { Task { await runDemoScript(start: status) } }
    }

    /// 宣傳影片：在座位 → 離開自動鎖定 → 回來自動解鎖 → 從 iPhone 鎖定 → 簡報遙控翻頁 → 結尾，約 26 秒。
    private func runDemoScript(start: LinkStatus) async {
        var status = start
        func step(_ caption: String, seconds: Double, _ change: (inout LinkStatus) -> Void = { _ in }) async {
            change(&status)
            status.sentAt = Date()
            link.updateDemo(status)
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

    /// App 不在前景時，把 Mac 的重要事件發成通知。從手機自己鎖定的不通知。
    private static func notify(_ status: LinkStatus) {
        guard UIApplication.shared.applicationState != .active, let event = status.event else { return }
        let body: String
        switch event {
        case .lockedAway: body = String(localized: "\(status.macName) 已自動鎖定：你離開了")
        case .unlockedWhileAway: body = String(localized: "你不在附近時，\(status.macName) 被手動解鎖了")
        case .lockedManually, .unlocked: return
        }
        let content = UNMutableNotificationContent()
        content.title = "Presence"
        content.body = body
        content.sound = event == .unlockedWhileAway ? .default : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
