import AppKit
import Observation
import os
import PresenceCore
import PresenceLink
import UserNotifications

/// 把藍牙訊號、判斷邏輯、螢幕狀態和使用者操作串在一起。
@Observable
final class AppModel {
    struct RSSIPoint: Identifiable, Equatable {
        let date: Date
        let rssi: Int
        var id: Date { date }
    }

    enum Status: Equatable {
        case needsDevice
        case bluetoothUnavailable(String)
        case paused(until: Date)
        /// 從 iPhone 或手錶簡報中：自動鎖定與解鎖暫停到 until。
        case presenting(until: Date)
        case suspended(ContextRules.Suspension, unlockToo: Bool)
        case lockPending(userActive: Bool)
        case waiting
        case near
        case leaving(remaining: TimeInterval)
        case away(DepartureReason)

        var title: String {
            switch self {
            case .needsDevice: String(localized: "還沒選擇裝置")
            case .bluetoothUnavailable(let reason): String(localized: "藍牙\(reason)")
            case .paused: String(localized: "已暫停")
            case .presenting: String(localized: "簡報中")
            case .suspended(let reason, let unlockToo):
                unlockToo
                    ? String(localized: "\(Self.describe(reason))，暫停自動鎖定與解鎖")
                    : String(localized: "\(Self.describe(reason))，暫停自動鎖定")
            case .lockPending(true): String(localized: "偵測到你還在操作，暫緩鎖定")
            case .lockPending(false): String(localized: "即將鎖定")
            case .waiting: String(localized: "等待訊號")
            case .near: String(localized: "在附近")
            case .leaving(let remaining): String(localized: "離開中，\(Int(remaining.rounded(.up))) 秒後鎖定")
            case .away(.weakSignal): String(localized: "不在附近")
            case .away(.signalLost): String(localized: "收不到訊號")
            }
        }

        /// 傳給 iPhone 與手錶的同一個狀態。
        var macPresence: MacPresence {
            switch self {
            case .needsDevice: .noDevice
            case .bluetoothUnavailable: .bluetoothOff
            case .paused, .presenting: .paused
            case .suspended: .suspended
            case .lockPending: .lockPending
            case .waiting: .waiting
            case .near: .near
            case .leaving: .leaving
            case .away: .away
            }
        }

        /// 跟 iPhone、手錶用同一套圖示，只有簡報與情境再分細一點。
        var symbol: String {
            switch self {
            case .presenting, .suspended(.presenting, _): "play.rectangle"
            case .suspended(.onACPower, _): "powerplug"
            case .suspended(.outsideSchedule, _): "calendar.badge.clock"
            default: macPresence.symbol
            }
        }

        static func describe(_ reason: ContextRules.Suspension) -> String {
            switch reason {
            case .presenting(let app): String(localized: "「\(app)」正在播放簡報")
            case .trustedNetwork(let name): String(localized: "在「\(name)」")
            case .onACPower: String(localized: "接著電源")
            case .outsideSchedule: String(localized: "不在設定的時段")
            }
        }
    }

    enum SetupItem: String, CaseIterable, Identifiable {
        case bluetooth, device, accessibility, password, legacyApp, location
        /// 開機後自動開始。沒有這個，重開機後 Presence 沒在跑，人離開也不會鎖。
        case loginItem
        var id: String { rawValue }
    }

    /// 第一次設定的三步。
    enum SetupStep: Int, CaseIterable, Identifiable {
        case device, unlock, autoStart
        var id: Int { rawValue }
    }

    /// 「剛才你還在座位上嗎？」這張卡片現在的樣子。
    enum LockAdjustment: Equatable {
        /// 正在問：對，調遠一點／沒事。
        case asking(LockCorrection.Suggestion)
        /// 已經調了，還可以復原。
        case applied(LockCorrection.Suggestion)
    }

    enum PasswordResult: Equatable {
        case saved
        case rejected(String)
        /// 確認到一半關掉了視窗，沒有存。
        case cancelled
    }

    var preferences: Preferences {
        didSet {
            guard preferences != oldValue else { return }
            store.save(preferences)
            apply(changesFrom: oldValue)
        }
    }

    let bluetooth = BluetoothMonitor()
    let session = ScreenSession()
    /// 示範模式的紀錄不存檔（見 Demo）。
    let log = Demo.isActive ? EventLog(directory: nil) : EventLog()
    /// 讓 iPhone 與 Apple Watch 的 Presence Remote 連進來。
    let link = LinkService()

    private(set) var group: PresenceGroup
    private(set) var automation = Automation()
    /// 每台裝置最近 3 分鐘收到的訊號，以及每秒一點的濾波結果（給訊號圖用）。
    private(set) var samples: [UUID: [RSSIPoint]] = [:]
    private(set) var smoothed: [UUID: [RSSIPoint]] = [:]
    private(set) var now = Date()
    /// 選單列圖示。只在真的換了時才更新：`status` 會讀 `now`，直接讀它會讓選單列每秒重畫。
    private(set) var menuBarSymbol = "ellipsis.circle"
    /// 這台 Mac 的名稱。`Host.current()` 很慢，啟動時查一次就好。
    private static let macName = Demo.isActive ? "MacBook Pro" : Host.current().localizedName ?? "Mac"
    private(set) var isUnlocking = false
    /// 正在自動解鎖的前半段：等 macOS 自己解鎖、等 iPhone 確認。
    private(set) var isConfirmingPresence = false
    /// 「想解鎖」的意圖：那一刻沒解成，之後每收到一筆訊號都能再試（見 UnlockIntent）。
    @ObservationIgnored private var intent = UnlockIntent()
    /// 正在等的那一次嘗試。
    @ObservationIgnored private var attempt: UnlockAttempt?
    /// 這個意圖已經試過幾次，以及走到哪、每一關花了多久。
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var trace: UnlockTrace?
    /// 打字前發現系統正在用手錶解鎖而停過一次。第二次還是這樣，就當作那個狀態卡住了，不再理它。
    @ObservationIgnored private var stoppedForWatch = false
    /// 打到一半被別的畫面打斷、還鎖著：密碼欄可能留著那幾個字，再打會接在後面，一定錯，還算一次失敗。
    /// 所以等螢幕暗掉、解開或重新鎖定，密碼欄重來了才再試。
    @ObservationIgnored private var passwordFieldHasLeftover = false
    /// 螢幕是你碰了鍵盤滑鼠才亮的，不是 Presence 叫醒的。
    @ObservationIgnored private var displayWokenByUser = false
    /// 上次 iPhone 確認失敗的時間與原因：之後一分鐘內只在 iPhone 連上時重試，
    /// 否則「失敗 → 叫醒螢幕 → 螢幕亮起又試一次」會一直循環。
    @ObservationIgnored private var lastUnconfirmedAt: Date?
    @ObservationIgnored private var lastPhoneProblem: UnlockBlocker?
    @ObservationIgnored private var missed = MissedUnlock()
    /// 剛才沒自動解鎖的原因；沒有要說的是 nil。文字見 `missedUnlockText`。
    private(set) var missedUnlock: UnlockBlocker?
    /// 正在確認剛輸入的密碼對不對。
    private(set) var isCheckingPassword = false
    private(set) var hasPassword = Demo.isActive || PasswordStore.exists
    private(set) var accessibilityGranted = Accessibility.isTrusted
    private(set) var loginItemEnabled = LoginItem.isEnabled
    private(set) var loginItemNeedsApproval = LoginItem.status == .requiresApproval
    private(set) var legacyAppRunning = LegacyBLEUnlock.runningApp != nil
    private(set) var hotKeyConflict = false
    /// 在座時間紀錄。
    private(set) var deskTime = DeskTimeStore.load()
    /// 已判定離開、但還在等（使用者仍在操作，或倒數通知中）的鎖定。
    private(set) var pendingLock: PendingLock?
    /// 送出鎖定、但 Mac 沒有真的鎖上。鎖上、或人回來了就變回 false。
    private(set) var lockFailed = false
    /// 送出去、還沒確認鎖上的鎖定。
    @ObservationIgnored private var lockReport: LockReport?
    @ObservationIgnored private var lockWatch: Task<Void, Never>?
    @ObservationIgnored private var lockCorrection = LockCorrection()
    /// 「剛才你還在座位上嗎？」的卡片；nil 就是不用顯示。
    private(set) var lockAdjustment: LockAdjustment?
    /// 正在量距離。這段時間人會走到門口，不能自動鎖，也不能自動解。
    private(set) var calibration: CalibrationRun?
    @ObservationIgnored private var calibratingUntil: Date?
    @ObservationIgnored private var absence = Absence()
    /// 這次離開的期間有人解鎖過。
    @ObservationIgnored private var someoneUnlockedWhileAway = false
    @ObservationIgnored private var lastArrivedAt: Date?
    /// 剛回來時桌面上方那一小句，幾秒後變回 nil。`onWelcomeBack` 在同一刻呼叫。
    private(set) var welcomeBack: WelcomeBack?
    @ObservationIgnored var onWelcomeBack: ((WelcomeBack) -> Void)?
    @ObservationIgnored private var pausedAway = PausedAwayReminder()
    /// 通知權限。讀 `notificationsDenied`，要的時候呼叫 `requestNotifications()`。
    private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    /// 要不要打開輸入密碼的視窗：點了「登入密碼好像改過了」的通知時設成 true，畫面顯示後自己設回 false。
    var showsPasswordEntry = false
    /// 第一次設定還沒走完，總覽只顯示三步的卡片。
    private(set) var isSettingUp = false
    /// 三步剛做完：「好了，走開試試看」。
    private(set) var setupJustFinished = false
    /// 總覽真的顯示過三步卡片。早就在用、只是補回權限或密碼的人，做完不用「走開試試看」。
    @ObservationIgnored var showedSetupSteps = false
    /// 還沒選裝置時，貼在 Mac 旁邊、訊號明顯最強的那一台。
    private(set) var closestDeviceID: UUID?
    @ObservationIgnored private var closestDevice = ClosestDevice()
    /// 簡報開始時設的暫停到期時間（見 isPresenting）。
    private var presentingUntil: Date?
    @ObservationIgnored private let remoteInput = RemoteInput()
    /// 手機的觸控板畫面開著（用來記錄開始與結束）。
    @ObservationIgnored private var remoteInputActive = false
    /// 上一次確認可以接受遠端操作的時間。
    @ObservationIgnored private var remoteInputChecked: Date?
    /// 遠端操作設的暫停到什麼時候；使用者自己暫停、或正在簡報時不會設。
    @ObservationIgnored private var remoteInputPausedUntil: Date?
    /// 簡報計時：手機設定，Mac 轉給所有連著的手機與手錶（見 LinkCommand.presentationTimer）。
    private var presentationStartedAt: Date?
    private var presentationMinutes: Int?
    /// 要畫雷射筆的螢幕寬高比，幾秒查一次（見 pointerScreenAspect）。
    @ObservationIgnored private var screenAspectCache: (aspect: Double, at: Date)?
    private(set) var currentNetwork: NetworkIdentity.Current?
    /// 正在播放簡報的 App（見 PresentationDetector）。
    private(set) var presentingApp: String?
    /// 上一次的簡報檢查還沒回來，這次就跳過，不要一直疊。
    @ObservationIgnored private var isCheckingPresentation = false
    private(set) var onACPower = PowerSource.isOnACPower
    let hasBattery = PowerSource.hasBattery

    @ObservationIgnored private let store: PreferencesStore
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var lastAutoUnlockAt: Date?
    @ObservationIgnored private var lastLockAt: Date?
    @ObservationIgnored private var mediaPausedByUs = false
    /// 鎖定之前有沒有在放音樂。人走遠時先在背景查好（見 `noteAudio`）。
    @ObservationIgnored private var audioWasPlaying: Bool?
    @ObservationIgnored private var bluetoothWasUnavailable = false
    @ObservationIgnored private var warnedMissingPassword = false
    /// 判定離開時因為暫停、切換使用者等原因沒鎖成；條件恢復後要補鎖。
    @ObservationIgnored private var lockOwed = false
    @ObservationIgnored private var lastSuspension: ContextRules.Suspension?
    /// 這次的鎖定是 Presence 做的：解鎖時要執行「回來時」的捷徑。
    @ObservationIgnored private var lockedByPresence = false
    /// 上次推送給 iPhone／手錶的狀態摘要；有變才推送。
    @ObservationIgnored private var lastLinkSignature = ""

    /// 給「捷徑」動作用：App 啟動後指向唯一的 AppModel。
    static weak var current: AppModel?

    struct PendingLock: Equatable {
        let reason: DepartureReason
        let since: Date
        var warnedAt: Date?
        var loggedActivity = false
    }

    private static let historyDuration: TimeInterval = 180
    /// 最近這麼多秒內有操作鍵盤或滑鼠，就算「還在操作」。
    private static let activityWindow: TimeInterval = 10
    /// 再怎麼操作，判定離開後最多暫緩這麼久就一定鎖定（避免別人一直動滑鼠讓它不鎖）。
    private static let activityCap: TimeInterval = 120
    /// 鎖定前通知的倒數秒數。
    private static let warningDuration: TimeInterval = 10
    /// 解鎖的經過寫在系統紀錄，不給使用者看，也不寫密碼有幾個字。
    @ObservationIgnored private let logger = Logger(subsystem: "com.chung.presence", category: "unlock")

    /// 進行中的一次自動解鎖。
    private final class UnlockAttempt {
        let startedAt = ContinuousClock.now
        let displayWasAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        let needsConfirmation: Bool
        var confirmation: LinkService.PresenceConfirmation?
        /// 不想解鎖了：離開、手動鎖定、暫停、睡眠。
        var isCancelled = false

        init(needsConfirmation: Bool) {
            self.needsConfirmation = needsConfirmation
        }

        var elapsed: TimeInterval { (ContinuousClock.now - startedAt) / .seconds(1) }
    }

    private enum LockOrigin {
        case departure(DepartureReason)
        case mac
        case remote
    }

    private struct LockReport {
        let origin: LockOrigin
        let sentAt: Date
        /// 送出那一刻的訊號，給事件腳本用。
        let rssi: Int?
        var confirmation: LockConfirmation
        /// 兩次都沒鎖上，最後讓螢幕睡眠；到這個時間還沒鎖上就算失敗。
        var giveUpAt: Date?
        var hasFailed = false

        /// 不用再一直看了。失敗之後才鎖上的，由系統的鎖定通知接手。
        var isSettled: Bool { hasFailed || (confirmation.isFinished && giveUpAt == nil) }
    }

    init() {
        // 要在下面第一次存偏好設定之前判斷：這時候還有偏好設定，就是舊版用過的 Mac
        if !Demo.isActive { Accessibility.adoptEarlierInstall() }
        #if DEBUG
        store = Demo.isActive ? PreferencesStore(defaults: Demo.defaults) : PreferencesStore()
        let prefs = Demo.isActive ? Demo.preferences : store.load()
        #else
        store = PreferencesStore()
        let prefs = store.load()
        #endif
        preferences = prefs
        group = PresenceGroup(devices: prefs.proximityByDevice, policy: prefs.devicePolicy, now: Date())
    }

    func start(afterUnexpectedExit: Bool = false) {
        Self.current = self
        HotKeyCenter.shared.onPress = { [weak self] in self?.lockNow() }
        registerHotKey()
        bluetooth.onSample = { [weak self] id, rssi, date in self?.handleSample(id, rssi, at: date) }
        bluetooth.onAvailabilityChange = { [weak self] availability in self?.handleAvailability(availability) }
        bluetooth.onTargetName = { [weak self] id, name in self?.preferences.fillName(id, with: name) }
        bluetooth.targets = Set(preferences.devices.map(\.id))
        bluetooth.activeMode = preferences.activeMode
        bluetooth.start()

        session.onEvent = { [weak self] event in self?.handleSession(event) }
        session.start()
        // 鎖著的時候才啟動（例如當機後被重新打開）：沒有「剛鎖上」那一刻可以記，從現在開始數你按了幾下
        if session.isLocked, !session.isDisplayAsleep { intent.watchKeys(from: ScreenSession.keyCount) }
        link.statusProvider = { [weak self] in self?.linkStatus ?? LinkStatus(macName: "Mac", presence: .waiting, summary: "", locked: false) }
        link.onCommand = { [weak self] command in self?.handleRemote(command) ?? nil }
        link.onPointer = { [weak self] update in self?.showPointer(update) }
        link.onInput = { [weak self] events, sentAt in self?.handleRemoteInput(events, sentAt: sentAt) }
        link.onInputDisconnected = { [weak self] in self?.endRemoteInput() }
        link.onDeviceConnected = { [weak self] _ in self?.companionDidConnect() }
        link.start()

        // 先讀一次密碼：鑰匙圈要問權限的話，讓對話框趁使用者在電腦前時出現，而不是藏在鎖定畫面後面
        if case .needsPermission = PasswordStore.read(allowUI: true) {
            log.add(.warning, String(localized: "鑰匙圈不允許 Presence 讀取密碼，請到「鎖定與解鎖」重新設定"))
        }

        Task { await refreshNetwork() }
        CameraCapture.removePhotos(olderThan: 30)
        refreshStatus()
        // 剛在系統設定允許了什麼、切回 Presence 時馬上反映，不用等下一次定時檢查
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshStatus()
                Task { [weak self] in await self?.refreshNotificationStatus() }
            }
        }
        Task { await refreshNotificationStatus() }
        resumeFinishedSetup()

        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick()
            }
        }
        if preferences.unlockEnabled, preferences.unlockMode == .typePassword, !Accessibility.isTrusted {
            log.add(.warning, String(localized: "沒有輔助使用權限，無法自動解鎖。請到「系統設定 › 隱私權與安全性 › 輔助使用」打開 Presence"))
        }
        if afterUnexpectedExit {
            log.add(.warning, String(localized: "Presence 上次沒有正常結束（可能是當機或被系統結束），已重新開啟"))
        }
        log.add(.info, String(localized: "Presence 已啟動"))
        #if DEBUG
        // 開發用：-PresenceTestConfirmation YES 等 iPhone 連上（最多 90 秒）後測一次加密確認，不用鎖定 Mac
        if UserDefaults.standard.bool(forKey: "PresenceTestConfirmation") {
            Task {
                for _ in 0..<90 where link.connected.isEmpty {
                    try? await Task.sleep(for: .seconds(1))
                }
                _ = await testCompanionConfirmation()
            }
        }
        #endif
    }

    // MARK: - 顯示用

    var hasDevices: Bool { !preferences.devices.isEmpty }

    /// 訊息裡用來稱呼「你的裝置」：只有一台就用它的名字。
    var subject: String {
        preferences.devices.count == 1 ? preferences.devices[0].displayName : String(localized: "所有裝置")
    }

    /// 目前判定在附近的裝置名稱。
    var nearDeviceNames: [String] {
        preferences.devices.filter { group.presence(of: $0.id) == .near }.map(\.displayName)
    }

    func smoothedRSSI(for id: UUID) -> Int? { group.engine(for: id)?.smoothedRSSI }

    /// 所有裝置中最強的濾波後訊號。
    var strongestRSSI: Int? { preferences.devices.compactMap { smoothedRSSI(for: $0.id) }.max() }

    var isPaused: Bool { automation.isPaused(at: now) }

    /// 一行文字的狀態，給選單列和「捷徑」用，例如「Weichung 在附近 · -52 dBm」。
    var statusLine: String {
        let status = status
        guard hasDevices else { return status.title }
        let rssi = strongestRSSI.map { " · \($0) dBm" } ?? ""
        if status == .near {
            return String(localized: "\(Self.list(nearDeviceNames)) 在附近\(rssi)")
        }
        if case .suspended = status { return status.title }
        return String(localized: "\(subject)：\(status.title)\(rssi)")
    }

    /// 依情境暫停自動鎖定的原因；nil 表示照常。
    var suspension: ContextRules.Suspension? {
        preferences.context.suspension(in: .init(networkID: currentNetwork?.id, onACPower: onACPower, date: now,
                                                 presentingApp: presentingApp))
    }

    var status: Status {
        #if DEBUG
        if let demo = Demo.demoCase?.status { return demo }
        #endif
        guard hasDevices else { return .needsDevice }
        switch bluetooth.availability {
        case .poweredOn: break
        case .unknown: return .waiting
        default: return .bluetoothUnavailable(bluetooth.availability.description)
        }
        if let until = automation.pausedUntil, now < until { return isPresenting ? .presenting(until: until) : .paused(until: until) }
        if let reason = suspension {
            return .suspended(reason, unlockToo: preferences.context.alsoSuspendUnlock)
        }
        if pendingLock != nil {
            return .lockPending(userActive: Self.idleSeconds < Self.activityWindow)
        }
        switch group.presence {
        case .unknown: return .waiting
        case .near: return .near
        case .leaving:
            guard case .remaining(let seconds) = group.departureCountdown(at: now) else { return .leaving(remaining: 0) }
            return .leaving(remaining: seconds)
        case .away(let reason, _): return .away(reason)
        }
    }

    /// 啟動時是否該直接打開主視窗：不設就完全不能用的項目，以及舊版 BLEUnlock 還在執行（兩個同時執行會互相干擾）。
    /// 「不在應用程式資料夾」照樣列在清單，但不在啟動時搶焦點。
    /// 「開機後自動開始」也不算：只是問一聲。
    var needsAttentionAtLaunch: Bool {
        pendingSetup.contains { [.bluetooth, .device, .accessibility, .password, .legacyApp].contains($0) }
    }

    /// 按過「不要再提醒」、Presence 仍不在「應用程式」資料夾：「一般」頁留一個搬移的入口。
    var showsMoveToApplicationsInGeneral: Bool {
        dismissedLocationReminder && !InstallLocation.isInApplications && !Demo.isActive
    }

    /// 「移到應用程式資料夾」按過「不要再提醒」。
    var dismissedLocationReminder = UserDefaults.standard.bool(forKey: AppModel.dismissedLocationKey) {
        didSet { if !Demo.isActive { UserDefaults.standard.set(dismissedLocationReminder, forKey: Self.dismissedLocationKey) } }
    }

    private static let dismissedLocationKey = "setup.dismissedLocationReminder"

    var pendingSetup: [SetupItem] {
        var items: [SetupItem] = []
        if bluetooth.availability == .unauthorized { items.append(.bluetooth) }
        if !hasDevices { items.append(.device) }
        if preferences.unlockEnabled, preferences.unlockMode == .typePassword {
            if !accessibilityGranted { items.append(.accessibility) }
            if !hasPassword { items.append(.password) }
        }
        if legacyAppRunning { items.append(.legacyApp) }
        if !InstallLocation.isInApplications, !Demo.isActive, !dismissedLocationReminder { items.append(.location) }
        if !autoStartIsSettled, InstallLocation.isInApplications || Demo.isActive { items.append(.loginItem) }
        return items
    }

    // MARK: - 第一次設定

    /// 「開機後自動開始」按過「不用」，或自己在「一般」頁關掉。永久記住，不再問。
    private(set) var declinedLoginItem = UserDefaults.standard.bool(forKey: AppModel.declinedLoginItemKey) {
        didSet { if !Demo.isActive { UserDefaults.standard.set(declinedLoginItem, forKey: Self.declinedLoginItemKey) } }
    }

    private static let declinedLoginItemKey = "setup.declinedLoginItem"
    private static let setupFinishedKey = "setup.finishedAt"

    /// 開機自動開始這件事已經有答案了。不在「應用程式」資料夾時要先搬過去，登記了也開不起來。
    private var autoStartIsSettled: Bool {
        if Demo.isActive { return Demo.demoCase != .setup }
        return loginItemEnabled || declinedLoginItem || (!InstallLocation.isInApplications && dismissedLocationReminder)
    }

    /// 三步各做完了沒。做完的留在原位打勾，不會消失。
    func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .device: hasDevices
        case .unlock: !preferences.unlockEnabled || preferences.unlockMode == .handOff || (accessibilityGranted && hasPassword)
        case .autoStart: autoStartIsSettled
        }
    }

    private func updateSetup() {
        let needsSteps = !isDone(.device) || !isDone(.unlock)
        // 前兩步做完後留著卡片，到第三步也回答了為止；早就在用的人只差第三步，不必看整張卡片
        let settingUp = needsSteps || (isSettingUp && !isDone(.autoStart))
        guard settingUp != isSettingUp else { return }
        isSettingUp = settingUp
        setupJustFinished = !settingUp && showedSetupSteps
        if !settingUp { showedSetupSteps = false }
    }

    /// 第三步的「完成」。打開的話，launchd 會開新的一份 Presence 接手，視窗會閃一下，回到總覽。
    /// 回傳錯誤訊息；nil 是成功。
    func finishSetup(launchAtLogin: Bool) -> String? {
        guard launchAtLogin else {
            declinedLoginItem = true
            refreshStatus()
            Task { await requestNotifications() }
            return nil
        }
        if Demo.isActive { return nil }
        // 通知權限交給接手的那一份問：這一份馬上會結束，問了也等不到回答
        UserDefaults.standard.set(Date(), forKey: Self.setupFinishedKey)
        let error = setLaunchAtLogin(true, returningTo: .overview)
        if error != nil { UserDefaults.standard.removeObject(forKey: Self.setupFinishedKey) }
        return error
    }

    /// 總覽上「重開機後要自動開始嗎？」的「不用」。
    func declineLoginItem() {
        declinedLoginItem = true
        refreshStatus()
    }

    func dismissSetupFinished() { setupJustFinished = false }

    /// 上一份 Presence 剛做完設定、把工作交給這一份：接著顯示「好了」，並請系統詢問通知權限。
    private func resumeFinishedSetup() {
        guard !Demo.isActive, let finished = UserDefaults.standard.object(forKey: Self.setupFinishedKey) as? Date else { return }
        UserDefaults.standard.removeObject(forKey: Self.setupFinishedKey)
        guard Date().timeIntervalSince(finished) < 60 else { return }
        setupJustFinished = true
        Task { await requestNotifications() }
    }

    // MARK: - 通知權限

    var notificationsDenied: Bool { notificationStatus == .denied }

    func refreshNotificationStatus() async {
        let status = await Notifier.authorizationStatus()
        if status != notificationStatus { notificationStatus = status }
    }

    /// 打開任何會發通知的開關時呼叫：還沒問過就請系統詢問。回傳現在能不能發通知。
    @discardableResult
    func requestNotifications() async -> Bool {
        let granted = await Notifier.requestAuthorization()
        await refreshNotificationStatus()
        return granted
    }

    private static let askedForNotificationsKey = "notifications.asked"

    /// 「鎖定後顯示原因」預設就開著，但從來沒人問過通知權限，等於不會響。
    /// 第一次由 Presence 鎖定、再解鎖回來時問一次：這時候才看得懂為什麼要問，也不會問在鎖定畫面上。
    private func askForNotificationsOnce() {
        guard !Demo.isActive, !UserDefaults.standard.bool(forKey: Self.askedForNotificationsKey) else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await refreshNotificationStatus()
            guard ScreenSession.queryLocked() == false else { return }
            UserDefaults.standard.set(true, forKey: Self.askedForNotificationsKey)
            if notificationStatus == .notDetermined { await requestNotifications() }
        }
    }

    // MARK: - 使用者操作

    func lockNow() { lockByHand(.mac) }

    private func lockByHand(_ origin: LockOrigin) {
        // 剛解開、還沒處理到的話先處理完：晚一步的「已解鎖」會把這次的鎖定紀錄和「自己鎖的」一起清掉
        session.refresh()
        cancelPendingLock()
        cancelIntent()
        automation.didLockManually(at: Date())
        lockCorrection.didLockManually()
        // 已經鎖著（例如手機又按一次）就不用再鎖、再記一筆
        guard ScreenSession.queryLocked() != true else { return }
        lock(origin)
    }

    func resumeAutoUnlock() {
        automation.resetFailures()
        log.add(.info, String(localized: "已恢復自動解鎖"))
    }

    func pause(for duration: TimeInterval) {
        cancelIntent()
        automation.pause(until: Date().addingTimeInterval(duration))
        now = Date()
        log.add(.info, String(localized: "暫停自動鎖定與解鎖 \(Self.describe(duration))"))
    }

    func resume() {
        automation.pause(until: nil)
        now = Date()
        log.add(.info, String(localized: "恢復自動鎖定與解鎖"))
    }

    func trustCurrentNetwork(named name: String) {
        guard let network = currentNetwork, !preferences.context.trustedNetworks.contains(where: { $0.id == network.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        preferences.context.trustedNetworks.append(.init(id: network.id, name: trimmed.isEmpty ? (network.ssid ?? String(localized: "信任的網路")) : trimmed))
    }

    func refreshNetwork() async {
        if Demo.isActive { return }
        let network = await NetworkIdentity.current()
        if network != currentNetwork { currentNetwork = network }
    }

    /// 情境頁打開時用 `.task { await model.keepNetworkFresh() }`：那一頁顯示目前的網路，沒設信任的網路也要更新。離開那頁就停。
    func keepNetworkFresh() async {
        while !Task.isCancelled {
            await refreshNetwork()
            try? await Task.sleep(for: .seconds(15))
        }
    }

    func addDevice(_ device: BluetoothMonitor.NearbyDevice) {
        preferences.addDevice(id: device.id, name: device.name)
        log.add(.info, String(localized: "開始監控 \(device.name ?? MonitoredDevice.unnamed)"))
    }

    func removeDevice(_ id: UUID) {
        let name = preferences.device(id)?.displayName ?? String(localized: "未命名裝置")
        preferences.removeDevice(id)
        log.add(.info, String(localized: "不再監控 \(name)"))
    }

    /// 「靠近感應」頁的移除：馬上停止監控，但整筆設定（名稱、門檻）交給頁面保管，按「復原」就原樣放回。
    /// 離開那一頁時才呼叫 `confirmRemoval` 寫進紀錄。
    func takeDevice(_ id: UUID) -> (device: MonitoredDevice, index: Int)? {
        guard let index = preferences.devices.firstIndex(where: { $0.id == id }) else { return nil }
        let device = preferences.devices[index]
        preferences.removeDevice(id)
        return (device, index)
    }

    func restoreDevice(_ device: MonitoredDevice, at index: Int) {
        guard preferences.device(device.id) == nil else { return }
        preferences.devices.insert(device, at: min(max(0, index), preferences.devices.count))
    }

    func confirmRemoval(of device: MonitoredDevice) {
        guard preferences.device(device.id) == nil else { return }
        log.add(.info, String(localized: "不再監控 \(device.displayName)"))
    }

    /// 驗證是正確的登入密碼才存進鑰匙圈。驗證要一兩秒，期間 `isCheckingPassword` 是 true；
    /// 呼叫的 Task 被取消（關掉視窗）就不存。
    func setPassword(_ password: String) async -> PasswordResult {
        guard !isCheckingPassword else { return .cancelled }
        isCheckingPassword = true
        let isCorrect = await PasswordStore.verifyInBackground(password)
        isCheckingPassword = false
        guard !Task.isCancelled else { return .cancelled }
        guard isCorrect else { return .rejected(String(localized: "密碼不正確，請輸入這個帳號的登入密碼")) }
        do {
            try PasswordStore.save(password)
        } catch {
            return .rejected(String(localized: "無法存入鑰匙圈：\(error.localizedDescription)"))
        }
        hasPassword = true
        warnedMissingPassword = false
        automation.resetFailures()
        // 「剛才沒自動解鎖：讀不到存好的密碼」已經處理好了，不要留到下次解鎖
        missed = MissedUnlock()
        updateMissedUnlock(at: Date())
        Notifier.remove(.passwordChanged)
        updateSetup()
        log.add(.info, String(localized: "已更新登入密碼"))
        return .saved
    }

    func removePassword() {
        PasswordStore.delete()
        hasPassword = false
        log.add(.info, String(localized: "已移除登入密碼，不會再自動解鎖"))
    }

    func setLaunchAtLogin(_ enabled: Bool, returningTo page: MainView.Section = .general) -> String? {
        if Demo.isActive { return nil }
        defer { refreshStatus() }
        // 自己關掉的，總覽不要再問要不要打開
        if !enabled { declinedLoginItem = true }
        do {
            if enabled {
                // 註冊後 launchd 會立刻開一個新的 Presence 接手（這個會被結束），請它回到設定頁
                AppInstance.requestWindowAfterHandoff(page: page)
                try LoginItem.register()
            } else if LoginItem.isRunningAsAgent {
                // 取消註冊會連同目前這個程序一起結束：先開一個一般的 Presence 接手，由它取消註冊
                Task {
                    try? await AppInstance.relaunch(arguments: ["-PresenceUnregisterAgent", "YES",
                                                                "-PresenceInitialSection", MainView.Section.general.rawValue])
                }
            } else {
                try LoginItem.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 複製到「應用程式」並從那裡重新開啟；新的那個會結束目前這個。
    func moveToApplications() async -> String? {
        if Demo.isActive { return nil }
        do {
            let url = try InstallLocation.copyToApplications()
            var arguments = ["-PresenceInitialSection", MainView.Section.overview.rawValue]
            if LoginItem.isEnabled { arguments += ["-PresenceReregisterAgent", "YES"] }
            try await AppInstance.relaunch(url, arguments: arguments)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 回傳 false 表示找不到可以匯入的舊版設定。
    @discardableResult
    func importLegacySettings() -> Bool {
        guard let imported = LegacyBLEUnlock.imported(into: preferences) else { return false }
        preferences = imported
        log.add(.info, String(localized: "已匯入舊版 BLEUnlock 的設定"))
        return true
    }

    func quitLegacyApp() {
        if Demo.isActive { return }
        LegacyBLEUnlock.runningApp?.terminate()
        Task {
            try? await Task.sleep(for: .seconds(1))
            refreshStatus()
        }
    }

    func refreshStatus() {
        defer { updateSetup() }
        if Demo.isActive {
            let isReady = Demo.demoCase != .setup
            set(\.hasPassword, isReady)
            set(\.accessibilityGranted, isReady)
            set(\.loginItemEnabled, isReady)
            set(\.loginItemNeedsApproval, false)
            set(\.legacyAppRunning, false)
            return
        }
        set(\.hasPassword, PasswordStore.exists)
        set(\.accessibilityGranted, Accessibility.isTrusted)
        let loginStatus = LoginItem.status
        set(\.loginItemEnabled, loginStatus == .enabled)
        set(\.loginItemNeedsApproval, loginStatus == .requiresApproval)
        set(\.legacyAppRunning, LegacyBLEUnlock.runningApp != nil)
    }

    /// 值真的變了才寫：每幾秒檢查一次，寫一樣的值也會讓看著它的畫面重算。
    private func set<Value: Equatable>(_ path: ReferenceWritableKeyPath<AppModel, Value>, _ value: Value) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    /// 校準：同時量每台裝置一段時間內的訊號中位數。樣本太少的裝置不會出現在結果裡。
    func measureRSSI(for seconds: Double) async -> [UUID: Int] {
        let start = Date()
        try? await Task.sleep(for: .seconds(seconds))
        var result: [UUID: Int] = [:]
        for (id, points) in samples {
            let values = points.filter { $0.date >= start }.map(\.rssi).sorted()
            if values.count >= 3 { result[id] = values[(values.count - 1) / 2] }
        }
        return result
    }

    // MARK: - 校準

    /// 校準最久這麼久，之後自動恢復上鎖。忘了關視窗也不會一直不鎖。
    private static let calibrationLimit: TimeInterval = 180

    /// 正在校準：不自動鎖，也不自動解。
    var isCalibrating: Bool { calibratingUntil.map { Date() < $0 } ?? false }

    /// 打開校準視窗時呼叫，開始量「坐好別動」那一段。進度看 `calibration`。
    func beginCalibration() {
        let t = Date()
        cancelIntent()
        // 離開只會回報一次：已經判定離開、還在暫緩的鎖定直接丟掉的話，校準完就一直不會鎖，要記成欠著
        if pendingLock != nil {
            cancelPendingLock()
            lockOwed = preferences.lockEnabled
        }
        calibration = CalibrationRun(devices: preferences.devices.map(\.id), at: t)
        calibratingUntil = t.addingTimeInterval(Self.calibrationLimit)
    }

    /// 坐著的量好了，使用者按了「開始」，準備走到門口。
    /// 時限從這裡重新算：他可能讀了很久才按，走到一半被鎖起來就白走了。
    func startCalibrationWalk() {
        // 沒在校準、或已經量完時不能重新算時限，不然會白白幾分鐘不鎖
        guard calibration?.phase == .readyToWalk else { return }
        let t = Date()
        calibration?.startWalking(at: t)
        calibratingUntil = t.addingTimeInterval(Self.calibrationLimit)
    }

    /// 關掉校準視窗時一定要呼叫。期間人離開過的話，接著就會補鎖。
    func endCalibration() {
        calibration = nil
        calibratingUntil = nil
    }

    /// 「就用這個」：只套用真的量出來的，其他裝置維持原本的設定。回傳有沒有套用任何一台。
    @discardableResult
    func applyCalibration() -> Bool {
        guard let calibration else { return false }
        var devices = preferences.devices
        for i in devices.indices {
            guard case .thresholds(let unlock, let lock) = calibration.result(for: devices[i].id)?.outcome else { continue }
            devices[i].unlockRSSI = unlock
            devices[i].lockRSSI = lock
        }
        guard devices != preferences.devices else { return false }
        preferences.devices = devices
        return true
    }

    /// 量完之後再等這麼久才恢復上鎖。人剛走回來坐下，用舊的門檻可能還判定不在，馬上恢復會鎖在他面前。
    private static let calibrationGrace: TimeInterval = 15

    /// 每秒，以及每收到一筆訊號時更新。量完就恢復上鎖，不必等使用者看完結果。
    private func updateCalibration(at t: Date, _ update: (inout CalibrationRun) -> Void) {
        if var run = calibration, run.phase != .finished {
            update(&run)
            calibration = run
            if run.phase == .finished, let until = calibratingUntil {
                calibratingUntil = min(until, t.addingTimeInterval(Self.calibrationGrace))
            }
        }
        if let until = calibratingUntil, t >= until { calibratingUntil = nil }
    }

    // MARK: - 「剛才你還在座位上嗎？」

    /// 「對，調遠一點」：套用建議，卡片變成「已調整」加「復原」。
    func acceptLockAdjustment() {
        guard case .asking(let suggestion) = lockAdjustment else { return }
        lockAdjustment = write(suggestion, undoing: false) ? .applied(suggestion) : nil
    }

    /// 「復原」：回到原本的數值，再問一次。
    func undoLockAdjustment() {
        guard case .applied(let suggestion) = lockAdjustment else { return }
        lockAdjustment = write(suggestion, undoing: true) ? .asking(suggestion) : nil
    }

    /// 「沒事」，或看過之後收起來。
    func dismissLockAdjustment() { lockAdjustment = nil }

    /// 只動鎖定的設定，絕不動解鎖門檻。目前的值跟建議時不一樣（期間在設定頁改過）就不寫，免得蓋掉。
    private func write(_ suggestion: LockCorrection.Suggestion, undoing: Bool) -> Bool {
        var new = preferences
        switch suggestion {
        case .lockThresholds(let changes):
            for i in new.devices.indices {
                guard let change = changes[new.devices[i].id] else { continue }
                let (from, to) = undoing ? (change.after, change.before) : (change.before, change.after)
                if new.devices[i].lockRSSI == from { new.devices[i].lockRSSI = to }
            }
        case .signalTimeout(let change):
            let (from, to) = undoing ? (change.after, change.before) : (change.before, change.after)
            if new.signalTimeout == from { new.signalTimeout = to }
        }
        guard new != preferences else { return false }
        preferences = new
        return true
    }

    // MARK: - 事件處理

    private func tick() {
        let t = Date()
        now = t
        releaseRemoteButtonsIfBlocked()
        let power = PowerSource.isOnACPower
        if power != onACPower { onACPower = power }
        if preferences.context.shouldCheckNetwork(tick: tickCount) { Task { await refreshNetwork() } }
        if tickCount.isMultiple(of: 2) { checkPresentation() }
        if tickCount.isMultiple(of: 15), !Demo.isActive { link.selfCheck() }
        noteSuspensionChange()
        handle(group.tick(at: t))
        absence.observe(group.presence, at: t)
        updateCalibration(at: t) { $0.tick(at: t) }
        payOwedLock()
        processPendingLock()
        updateDeskTime(at: t)
        updatePausedAway(at: t)
        noteAudio()
        pushLinkStatusIfChanged()

        var next = automation
        next.observe(group.presence, rearm: ProximitySettings.default.manualLockRearm, at: t)
        if next != automation { automation = next }

        let cutoff = t.addingTimeInterval(-Self.historyDuration)
        for device in preferences.devices {
            if let value = smoothedRSSI(for: device.id) {
                smoothed[device.id, default: []].append(RSSIPoint(date: t, rssi: value))
            }
        }
        for id in samples.keys where samples[id]?.first.map({ $0.date < cutoff }) == true {
            samples[id]?.removeAll { $0.date < cutoff }
        }
        for id in smoothed.keys where smoothed[id]?.first.map({ $0.date < cutoff }) == true {
            smoothed[id]?.removeAll { $0.date < cutoff }
        }

        session.refresh()
        let symbol = status.symbol
        if symbol != menuBarSymbol { menuBarSymbol = symbol }
        updateMissedUnlock(at: t)
        if !hasDevices {
            set(\.closestDeviceID, closestDevice.update(recentNearby(at: t), at: t))
        }

        tickCount += 1
        // 第一次設定時每秒看一次：在系統設定允許了什麼，切回來就要看到打勾
        if tickCount.isMultiple(of: 5) || isSettingUp { refreshStatus() }
    }

    /// 要不要因為播簡報而不鎖。整段在背景查：問系統「誰讓螢幕亮著」要二十幾毫秒，在這裡做動畫會頓一下。
    private func checkPresentation() {
        guard !Demo.isActive, !isCheckingPresentation else { return }
        guard preferences.context.pauseWhilePresenting else {
            set(\.presentingApp, nil)
            return
        }
        isCheckingPresentation = true
        Task {
            let app = await PresentationDetector.presentingAppInBackground()
            isCheckingPresentation = false
            set(\.presentingApp, app)
        }
    }

    /// 附近每一台最近 5 秒內的訊號。
    private func recentNearby(at t: Date) -> [UUID: Int] {
        Dictionary(bluetooth.nearby.filter { t.timeIntervalSince($0.lastSeen) < 5 }.map { ($0.id, $0.rssi) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func updatePausedAway(at t: Date) {
        // 簡報與遠端操作設的暫停不算：那是正在用，不是忘了
        let until = automation.pausedUntil.flatMap { $0 == presentingUntil || $0 == remoteInputPausedUntil ? nil : $0 }
        pausedAway.update(manualPauseUntil: until, presence: group.presence, idle: Self.idleSeconds,
                          screenLocked: session.isLocked, at: t)
    }

    private func updateMissedUnlock(at t: Date) {
        #if DEBUG
        if Demo.demoCase == .missed {
            set(\.missedUnlock, .phoneNotConnected)
            return
        }
        #endif
        let blocker = missed.message(at: t)
        // 已停用時總覽本來就有一列說明，不用講兩次
        set(\.missedUnlock, automation.isBlockedByFailures && blocker == .stoppedAfterFailures ? nil : blocker)
    }

    private func handleSample(_ id: UUID, _ rssi: Int, at date: Date) {
        samples[id, default: []].append(RSSIPoint(date: date, rssi: rssi))
        updateCalibration(at: date) { $0.record(device: id, rssi: rssi, at: date) }
        handle(group.record(device: id, rssi: rssi, at: date))
        // 想解鎖、但剛才那一刻訊號不夠強：每收到一筆就再看一次
        if session.isLocked, intent.isActive(at: date) { evaluateUnlock() }
    }

    /// 只在兩個時機開始想解鎖（和 BLEUnlock 相同）：判斷邏輯回報「走回來了」（要真的離開過才會再回報），
    /// 或螢幕被你叫醒（碰了鍵盤滑鼠）。之後一小段時間內每收到訊號都會再試（見 UnlockIntent），
    /// 但不是一直都試，否則你在座位上按 ⌃⌘Q 鎖定後會立刻被解鎖。
    private func handle(_ change: PresenceChange?) {
        #if DEBUG
        if Demo.demoCase != nil { return }
        #endif
        switch change {
        case .departed(let reason):
            cancelIntent()
            handleDeparture(reason)
        case .arrived:
            lockOwed = false
            lastArrivedAt = Date()
            clearLockFailure()
            // 你回來時 Mac 是開著的，等一下不會再解鎖，這次離開的事到此為止
            if !session.isLocked { someoneUnlockedWhileAway = false }
            beginIntent(.arrived)
            evaluateUnlock()
        case nil: break
        }
    }

    private func payOwedLock() {
        guard lockOwed else { return }
        guard case .away(let reason, _) = group.presence else {
            lockOwed = false
            return
        }
        handleDeparture(reason)
    }

    private func handleDeparture(_ reason: DepartureReason) {
        guard hasDevices, preferences.lockEnabled else {
            lockOwed = false
            return
        }
        if ScreenSession.queryLocked() == true {
            lockOwed = false
            return
        }
        guard session.isSessionActive, !session.isSystemSleeping, suspension == nil, !isCalibrating,
              automation.shouldLock(lockEnabled: true, screenLocked: false, at: Date()) else {
            lockOwed = true
            return
        }
        lockOwed = false
        beginPendingLock(reason)
    }

    private func beginPendingLock(_ reason: DepartureReason) {
        guard pendingLock == nil else { return }
        pendingLock = PendingLock(reason: reason, since: Date())
        processPendingLock()
    }

    private func cancelPendingLock() {
        guard pendingLock != nil else { return }
        pendingLock = nil
        Notifier.remove(.lockWarning)
    }

    /// 判定離開後真正鎖定之前：使用者還在操作就暫緩（有上限），開了倒數通知就先通知。
    private func processPendingLock() {
        guard var pending = pendingLock else { return }
        let t = Date()
        guard case .away = group.presence, ScreenSession.queryLocked() != true else {
            cancelPendingLock()
            return
        }
        // 暫停、切換使用者、情境改變或開始校準：改成條件恢復後補鎖
        guard session.isSessionActive, !session.isSystemSleeping, suspension == nil, !isCalibrating,
              automation.shouldLock(lockEnabled: preferences.lockEnabled, screenLocked: false, at: t) else {
            cancelPendingLock()
            lockOwed = preferences.lockEnabled
            return
        }

        let waitForActivity = preferences.stayUnlockedWhileActive || preferences.warnBeforeLock
        if waitForActivity, t.timeIntervalSince(pending.since) < Self.activityCap, Self.idleSeconds < Self.activityWindow {
            // 已經發出倒數通知後又有操作，就當作取消倒數，等操作停下來再重新開始
            if pending.warnedAt != nil {
                pending.warnedAt = nil
                Notifier.remove(.lockWarning)
            }
            if !pending.loggedActivity {
                pending.loggedActivity = true
                log.add(.info, String(localized: "你的裝置不在附近，但你還在操作，先不鎖定"))
            }
            pendingLock = pending
            return
        }
        if preferences.warnBeforeLock {
            guard let warnedAt = pending.warnedAt else {
                pending.warnedAt = t
                pendingLock = pending
                Notifier.post(.lockWarning, String(localized: "10 秒後鎖定這台 Mac，動一下滑鼠或鍵盤可以取消"))
                return
            }
            if t.timeIntervalSince(warnedAt) < Self.warningDuration { return }
        }
        pendingLock = nil
        Notifier.remove(.lockWarning)
        lock(.departure(pending.reason))
    }

    /// 已經發出鎖定預告時還剩幾秒；沒有預告是 nil。
    var secondsUntilLock: TimeInterval? {
        guard let warnedAt = pendingLock?.warnedAt else { return nil }
        return max(0, Self.warningDuration - now.timeIntervalSince(warnedAt))
    }

    /// 距離上次操作鍵盤、滑鼠或觸控板過了幾秒。
    static var idleSeconds: TimeInterval {
        if Demo.isActive { return .infinity }
        let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown,
                                    .otherMouseDown, .leftMouseDragged, .scrollWheel]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }

    private func updateDeskTime(at t: Date) {
        let atDesk = group.presence == .near && !session.isSystemSleeping
        deskTime.update(near: atDesk, at: t)
        if preferences.sittingReminderEnabled,
           deskTime.shouldRemind(every: preferences.sittingReminderInterval, at: t) {
            Notifier.post(.sitting, title: String(localized: "該起來走走了"),
                          String(localized: "你已經連續坐了 \(Self.describe(deskTime.currentDuration(at: t)))"))
        }
        if tickCount.isMultiple(of: 60) { DeskTimeStore.save(deskTime) }
    }

    // MARK: - 鎖定

    /// 先送出鎖定，其他的都不能擋在前面。廣播、紀錄、通知等真的鎖上了才做（見 `didLock`）：
    /// 鎖上要約 0.2 秒，送出的當下就說「已鎖定」，沒鎖成時手機會收到錯的消息。
    private func lock(_ origin: LockOrigin) {
        session.refresh() // 理由同 `lockByHand`
        let t = Date()
        clearLockFailure()
        lockAdjustment = nil
        lastLockAt = t
        lockedByPresence = true
        lockReport = LockReport(origin: origin, sentAt: t, rssi: strongestRSSI,
                                confirmation: LockConfirmation(method: preferences.lockMethod == .screensaver ? .screensaver : .lockScreen,
                                                               sentAt: t))
        switch preferences.lockMethod {
        case _ where Demo.isActive: ScreenSession.demoLocked = true
        case .lockScreen: ScreenControl.lockScreen()
        case .screensaver: ScreenControl.startScreensaver()
        }
        watchLock()

        if case .departure(let reason) = origin {
            lockCorrection.didLock(reason: reason, readings: group.weakReadings, at: t)
            if preferences.pauseMedia { pauseMedia() }
        }
        if let name = preferences.shortcutOnLeave { ShortcutsRunner.run(name) }
    }

    /// 人不在附近、還沒鎖定時每秒查一次。等到鎖定時才查有兩個問題：第一次查會慢 0.1 秒，拖到鎖定；
    /// 改成鎖定之後查，又會把系統的鎖定音效當成音樂，解鎖後憑空播起來。
    private func noteAudio() {
        guard preferences.pauseMedia, !Demo.isActive, !session.isLocked, group.presence != .near else {
            if group.presence == .near { audioWasPlaying = nil }
            return
        }
        Task {
            let isPlaying = await MediaControl.isAudioPlayingInBackground()
            if !session.isLocked { audioWasPlaying = isPlaying }
        }
    }

    private func pauseMedia() {
        guard audioWasPlaying ?? MediaControl.isAudioPlaying() else { return }
        MediaControl.pause()
        // 只有暫停後聲音真的停了，才代表是我們停的；否則（例如視訊會議開著）解鎖後不要亂播
        Task {
            try? await Task.sleep(for: .seconds(1))
            mediaPausedByUs = !MediaControl.isAudioPlaying()
        }
    }

    /// 送出鎖定之後這麼久才鎖上的，就不當作是那一次造成的。
    private static let lockReportLifetime: TimeInterval = 60

    /// 每 0.1 秒看一次有沒有真的鎖上；系統的鎖定通知先到的話就用那個（見 `handleSession`），只會回報一次。
    private func watchLock() {
        lockWatch?.cancel()
        lockWatch = Task {
            while !Task.isCancelled, let report = lockReport, !report.isSettled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                session.refresh()
                pollLock()
            }
        }
    }

    /// 回傳 true 表示剛剛確認鎖上了，而且已經寫了紀錄。
    @discardableResult
    private func pollLock() -> Bool {
        guard var report = lockReport else { return false }
        let t = Date()
        let action = report.confirmation.poll(locked: ScreenSession.queryLocked(), at: t)
        lockReport = report
        switch action {
        case .reportLocked:
            lockReport = nil
            didLock(report)
            return true
        case .lockAgain:
            if case .screensaver = preferences.lockMethod {
                log.add(.warning, String(localized: "螢幕保護程式啟動後沒有鎖定，已改用鎖定螢幕。請到系統設定把「螢幕保護程式啟動或螢幕關閉後要求密碼」設為「立即」。"))
            }
            ScreenControl.lockScreen()
        case .reportFailure:
            // 人不在電腦前的話，最後再試一次讓螢幕睡眠；設了「螢幕關閉後要求密碼」就會鎖上
            if case .mac = report.origin {
                didFailToLock()
            } else {
                ScreenControl.sleepDisplay()
                lockReport?.giveUpAt = t.addingTimeInterval(2)
            }
        case .none:
            if let giveUpAt = report.giveUpAt, t >= giveUpAt, !lockFailed { didFailToLock() }
        }
        return false
    }

    private func didLock(_ report: LockReport) {
        clearLockFailure()
        let message: String
        switch report.origin {
        case .departure(.weakSignal): message = String(localized: "你離開了，已自動鎖定")
        case .departure(.signalLost): message = String(localized: "收不到手機的訊號，已自動鎖定")
        case .mac: message = String(localized: "手動鎖定")
        case .remote: message = String(localized: "從 iPhone 或手錶鎖定")
        }
        log.add(.locked, message)
        guard case .departure(let reason) = report.origin else {
            broadcast(.lockedManually)
            return
        }
        broadcast(.lockedAway)
        if preferences.notifyOnLock { Notifier.post(.locked, message) }
        EventScript.run(reason == .weakSignal ? .away : .lost, rssi: report.rssi)
    }

    private func didFailToLock() {
        lockReport?.hasFailed = true
        lockFailed = true
        log.add(.warning, String(localized: "鎖定失敗：送出鎖定後螢幕仍未鎖定"))
        Notifier.post(.lockFailed, title: String(localized: "Mac 沒有鎖上"), String(localized: "螢幕還開著，請再鎖一次"), button: .lockAgain)
        pushLinkStatusIfChanged()
    }

    /// 鎖上了、又按了一次鎖定、或人回來了：不用再提醒沒鎖上。
    private func clearLockFailure() {
        guard lockFailed else { return }
        lockFailed = false
        lockReport = nil
        Notifier.remove(.lockFailed)
    }

    // MARK: - 解鎖

    /// 自動輸入密碼前要不要先等 iPhone 的加密確認。
    var requiresCompanionConfirmation: Bool {
        preferences.requireCompanionConfirmation && !link.devices.isEmpty
            && preferences.unlockEnabled && preferences.unlockMode == .typePassword
    }

    /// 開始（或延長）想解鎖的意圖。沒鎖著時不開始，否則剛回來 60 秒內自己按 ⌃⌘Q 會馬上又被解開。
    private func beginIntent(_ source: UnlockIntent.Source) {
        let t = Date()
        guard session.isLocked, preferences.unlockEnabled, hasDevices, !automation.isPaused(at: t), !isCalibrating else { return }
        if attempt == nil, !intent.isActive(at: t) {
            trace = UnlockTrace(source: source, at: t)
            attempts = 0
            stoppedForWatch = false
        }
        intent.begin(source, at: t)
    }

    /// 不想解鎖了：離開、手動鎖定、暫停、睡眠。正在等的那一次也停下來；已經開始打字就讓它打完。
    private func cancelIntent() {
        intent.clear()
        guard let attempt else { return }
        attempt.isCancelled = true
        link.cancelPresenceConfirmation()
    }

    /// 現在不能自動解鎖的原因；nil 表示可以試。
    private func unlockBlocker(at t: Date) -> UnlockBlocker? {
        var conditions = UnlockConditions()
        conditions.unlockEnabled = preferences.unlockEnabled
        conditions.suspendedByContext = preferences.context.alsoSuspendUnlock && suspension != nil
        conditions.typesPassword = preferences.unlockMode == .typePassword
        conditions.accessibilityGranted = accessibilityGranted
        conditions.hasPassword = hasPassword
        conditions.isClose = group.canUnlock
        conditions.displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        conditions.wakesDisplay = preferences.wakeOnProximity
        if requiresCompanionConfirmation, let last = lastUnconfirmedAt, t.timeIntervalSince(last) < 60 {
            conditions.recentPhoneProblem = lastPhoneProblem
        }
        return automation.unlockBlocker(under: conditions, at: t)
    }

    private func evaluateUnlock(afterCompanionConnected: Bool = false) {
        let t = Date()
        guard attempt == nil, !isUnlocking, hasDevices, session.isLocked, session.isSessionActive, !session.isSystemSleeping,
              !isCalibrating, !passwordFieldHasLeftover, afterCompanionConnected || intent.isActive(at: t) else { return }
        // 你自己在打密碼：這次螢幕亮著的期間都不插手
        if intent.yieldIfUserTyped(keyCount: ScreenSession.keyCount) {
            trace?.outcome = .userTyping
            return
        }
        if let blocker = unlockBlocker(at: t) {
            if blocker == .weakSignal { trace?.outcome = .weakSignal }
            missed.note(blocker, at: t)
            return
        }
        guard automation.shouldAttemptUnlock(canUnlock: group.canUnlock, screenLocked: session.isLocked, at: t) else { return }
        #if DEBUG
        if Demo.isActive {
            demoUnlock()
            return
        }
        #endif
        automation.didAttemptUnlock(at: t)
        if preferences.unlockMode == .handOff {
            // 不碰密碼：喚醒螢幕，讓 macOS 內建的 Apple Watch 解鎖或 Touch ID 接手。叫醒一次就夠了
            intent.clear()
            // 這個模式一定要喚醒螢幕，否則回來時什麼都不會發生（所以不看「靠近時喚醒螢幕」，畫面上也不顯示那個開關）
            guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 else { return }
            Unlocker.dismissScreensaver()
            ScreenControl.keepDisplayAwake(for: 60)
            ScreenControl.wakeDisplay()
            log.add(.info, String(localized: "\(Self.list(nearDeviceNames)) 在附近，已喚醒螢幕"))
            return
        }

        attempts += 1
        if trace == nil {
            trace = UnlockTrace(source: .displayWoke, at: t)
        } else if attempts > 1 {
            trace?.beginRetry()
        }
        trace?.note(group.unlockEvidence)
        let new = UnlockAttempt(needsConfirmation: requiresCompanionConfirmation)
        attempt = new
        isConfirmingPresence = true
        Task {
            await runUnlock(new)
            isConfirmingPresence = false
            isUnlocking = false
            attempt = nil
        }
    }

    private func runUnlock(_ attempt: UnlockAttempt) async {
        switch await waitBeforeTyping(attempt) {
        case .alreadyUnlocked:
            link.cancelPresenceConfirmation()
            noteSystemUnlock(attempt)
        case .cancelled:
            trace?.outcome = .cancelled
            automation.cancelAttempt()
        case .userTyping:
            link.cancelPresenceConfirmation()
            trace?.outcome = .userTyping
            automation.cancelAttempt()
        case .unconfirmed(let result):
            handleUnconfirmed(result)
        case .mayType:
            // 等的期間可能又走開了。這時才是最後一關，所以比「開始試」更嚴（見 PresenceGroup.stillHere）
            guard group.stillHere(at: Date()) else {
                automation.cancelAttempt()
                trace?.outcome = .weakSignal
                missed.note(.weakSignal, at: Date())
                if intent.shouldNoteWeakSignal() { log.add(.info, String(localized: "訊號變弱，等下一次確認")) }
                return
            }
            await typePassword(attempt)
        }
    }

    private enum WaitResult {
        case mayType
        case alreadyUnlocked
        case cancelled
        case userTyping
        case unconfirmed(LinkService.PresenceConfirmation)
    }

    /// 叫醒螢幕，等 macOS 自己用 Apple Watch 解鎖（要等多久見 WatchUnlockWait），同時請 iPhone 確認，兩邊都好了才能打字。
    /// 期間被解開、被取消、或你自己在打密碼，就停下來。
    private func waitBeforeTyping(_ attempt: UnlockAttempt) async -> WaitResult {
        Unlocker.dismissScreensaver()
        ScreenControl.keepDisplayAwake(for: 60)
        ScreenControl.wakeDisplay()
        if attempt.needsConfirmation {
            Task {
                let result = await link.confirmPresence(within: Self.confirmationTimeout)
                attempt.confirmation = result
                guard case .confirmed(_, let rssi) = result else { return }
                trace?.mark(.phoneAnswered, at: Date())
                trace?.phoneRSSI = rssi
            }
        }
        var wait = WatchUnlockWait(watchUnlockEnabled: WatchUnlockState.isEnabled,
                                   typedStreak: UserDefaults.standard.integer(forKey: Self.typedStreakKey),
                                   displayWokenByUser: displayWokenByUser, isRetry: attempts > 1)
        while true {
            try? await Task.sleep(for: .milliseconds(100))
            let t = Date()
            if ScreenSession.queryLocked() == false {
                // 趁這次嘗試還在，讓「已解鎖」的事件先走完，才不會被記成手動解鎖
                session.refresh()
                return .alreadyUnlocked
            }
            if attempt.isCancelled { return .cancelled }
            if intent.yieldIfUserTyped(keyCount: ScreenSession.keyCount) { return .userTyping }

            let inProgress = WatchUnlockState.isInProgress
            if let since = session.displayAwakeSince { trace?.mark(.displayOn, at: since) }
            if inProgress == true {
                trace?.mark(.watchStarted, at: t)
            } else if inProgress == false, trace?.milliseconds(.watchStarted) != nil {
                trace?.mark(.watchEnded, at: t)
            }
            guard wait.decide(elapsed: attempt.elapsed, displayAwakeFor: session.displayAwake(at: t),
                              inProgress: inProgress) == .mayType else { continue }
            guard attempt.needsConfirmation else { return .mayType }
            switch attempt.confirmation {
            case nil: continue
            case .confirmed:
                lastUnconfirmedAt = nil
                return .mayType
            case .some(let result): return .unconfirmed(result)
            }
        }
    }

    private static let typedStreakKey = "unlock.typedWithoutSystemStreak"

    /// 這次是系統（多半是 Apple Watch）自己解開的，之後要不要恢復等滿 5 秒。
    private func noteSystemUnlock(_ attempt: UnlockAttempt) {
        guard WatchUnlockWait.resetsTypedStreak(displayWasAsleep: attempt.displayWasAsleep, unlockedAfter: attempt.elapsed,
                                                watchUnlockEnabled: WatchUnlockState.isEnabled) else { return }
        UserDefaults.standard.set(0, forKey: Self.typedStreakKey)
    }

    /// 最多等多久：比解鎖嘗試的間隔（10 秒）長，之後才連上的裝置可以重試（見 companionDidConnect）。
    private static let confirmationTimeout: TimeInterval = 12

    private func handleUnconfirmed(_ result: LinkService.PresenceConfirmation) {
        let t = Date()
        let message, notice: String
        let blocker: UnlockBlocker
        if case .noDevice = result {
            blocker = .phoneNotConnected
            trace?.outcome = .phoneNotConnected
            message = String(localized: "iPhone 沒連上，這次不自動解鎖")
            notice = String(localized: "iPhone 沒連上，請用 Touch ID 或密碼解鎖")
        } else {
            blocker = .phoneNoResponse
            trace?.outcome = .phoneNoResponse
            message = String(localized: "iPhone 沒有回應，這次不自動解鎖")
            notice = String(localized: "iPhone 沒有回應，請用 Touch ID 或密碼解鎖")
        }
        lastUnconfirmedAt = t
        lastPhoneProblem = blocker
        missed.note(blocker, at: t)
        // 你坐在鎖著的 Mac 前、iPhone 一直沒連上時會一再重試；同一個原因十分鐘只說一次
        if missed.shouldNotify(blocker, at: t) {
            log.add(.warning, message, trace: takeTrace())
            Notifier.post(.unlockProblem, notice)
        }
        wakeForManualUnlock()
    }

    /// 每個意圖的經過最多寫進一筆紀錄。
    private func takeTrace() -> UnlockTrace? {
        defer { trace = nil }
        return trace
    }

    /// 沒有自動解鎖時叫醒螢幕，讓你可以馬上用 Apple Watch 或 Touch ID 解鎖。
    private func wakeForManualUnlock() {
        guard preferences.wakeOnProximity, session.isLocked else { return }
        Unlocker.dismissScreensaver()
        ScreenControl.keepDisplayAwake(for: 60)
        ScreenControl.wakeDisplay()
    }

    /// 「iPhone 遙控」頁的測試按鈕：跟解鎖前一樣請 iPhone 確認，回傳結果並寫進紀錄。
    func testCompanionConfirmation() async -> String {
        let started = ContinuousClock.now
        let result = await link.confirmPresence(within: Self.confirmationTimeout)
        let message = switch result {
        case .confirmed(let name, _): String(localized: "\(name) 有回應")
        case .noDevice: String(localized: "沒有已配對的 iPhone 連上")
        case .noResponse: String(localized: "iPhone 連著但沒有回應，請更新 Presence Remote")
        }
        logger.notice("companion test took \(Int((ContinuousClock.now - started) / .milliseconds(1))) ms")
        log.add(.info, String(localized: "試試看 iPhone 會不會回應：\(message)"))
        return message
    }

    /// 確認失敗後一分鐘內 iPhone 才連上：再試一次。
    private func companionDidConnect() {
        guard let last = lastUnconfirmedAt, Date().timeIntervalSince(last) < 60 else { return }
        lastPhoneProblem = nil
        evaluateUnlock(afterCompanionConnected: true)
    }

    private func typePassword(_ attempt: UnlockAttempt) async {
        let password: String
        switch PasswordStore.read(allowUI: false) {
        case .success(let value):
            password = value
        case .notFound:
            hasPassword = false
            missed.note(.noPassword, at: Date())
            intent.clear()
            warnOnce(String(localized: "還沒設定登入密碼，無法自動解鎖"))
            return
        case .needsPermission:
            missed.note(.passwordUnreadable, at: Date())
            intent.clear()
            warnOnce(String(localized: "鑰匙圈不允許 Presence 讀取密碼，請到「鎖定與解鎖」重新設定"))
            return
        case .failed(let status):
            missed.note(.passwordUnreadable, at: Date())
            intent.clear()
            warnOnce(String(localized: "讀取鑰匙圈失敗（\(status)），這次沒有自動解鎖"))
            return
        }

        isConfirmingPresence = false
        isUnlocking = true
        let outcome = await Unlocker.unlock(
            with: password,
            displayAwakeFor: { self.session.displayAwake(at: Date()) },
            stopReason: { self.reasonToStopTyping(attempt) },
            hasStrayKey: { self.intent.hasStrayKey(keyCount: ScreenSession.keyCount) },
            willType: { self.trace?.mark(.typingStarted, at: Date()) },
            didType: { self.ignoreOwnKeys() }
        )
        switch outcome {
        case .unlocked:
            lastAutoUnlockAt = Date()
            automation.unlockSucceeded()
            let defaults = UserDefaults.standard
            defaults.set(defaults.integer(forKey: Self.typedStreakKey) + 1, forKey: Self.typedStreakKey)
            // 趁 isUnlocking 還是 true 讓事件先走完，才知道是 Presence 解開的
            session.refresh()
        case .stoppedBeforeTyping(let reason):
            automation.cancelAttempt()
            switch reason {
            case .userIsTyping: trace?.outcome = .userTyping
            case .cancelled: trace?.outcome = .cancelled
            // 再等一輪；下一輪還是這樣，就當作那個狀態卡住了，照樣打
            case .watchIsUnlocking: stoppedForWatch = true
            }
        case .stillLocked:
            // 密碼可能改過了：不要趁這次意圖還沒過期就接著再打，連打幾次錯的會被系統擋更久
            intent.clear()
            automation.unlockAttemptFailed()
            missed.note(.typingFailed, at: Date())
            trace?.outcome = .stillLocked
            if automation.isBlockedByFailures {
                log.add(.unlockFailed, String(localized: "連續 \(Automation.maximumFailures) 次自動解鎖失敗，已停止自動解鎖。可以在「鎖定與解鎖」恢復或重設密碼"),
                        trace: takeTrace())
            } else {
                log.add(.unlockFailed, String(localized: "自動解鎖失敗，螢幕仍是鎖定"), trace: takeTrace())
            }
        case .interrupted(let leftText):
            trace?.outcome = .interrupted
            if ScreenSession.queryLocked() == false {
                // 多半是 Apple Watch 比較慢、在我們打字時才解開
                didUnlockBySystem(attempt)
            } else if leftText {
                intent.clear()
                passwordFieldHasLeftover = true
            }
            log.add(.info, String(localized: "輸入途中螢幕已經解鎖或換了畫面，已停止輸入"))
        case .displayDidNotWake:
            // 外接螢幕可能亮得慢，隔一下再試一次；還是不亮就算了，不要一直記
            if attempts > 1 { intent.clear() }
            missed.note(.displayDidNotWake, at: Date())
            trace?.outcome = .displayDidNotWake
            log.add(.warning, String(localized: "螢幕沒有亮起，這次沒有解鎖"), trace: takeTrace())
        case .noAccessibility:
            accessibilityGranted = false
            missed.note(.noAccessibility, at: Date())
            log.add(.warning, String(localized: "沒有輔助使用權限，無法自動解鎖"))
        case .notLocked:
            didUnlockBySystem(attempt)
        }
    }

    /// 還沒打完就已經解開了，不是 Presence 打字解的。
    private func didUnlockBySystem(_ attempt: UnlockAttempt) {
        noteSystemUnlock(attempt)
        isUnlocking = false
        session.refresh()
    }

    /// 打第一段字之前的最後一次檢查。
    private func reasonToStopTyping(_ attempt: UnlockAttempt) -> Unlocker.StopReason? {
        if attempt.isCancelled { return .cancelled }
        // 開始試之後可能過了好幾秒：這期間關掉自動解鎖、按了暫停、開始校準或簡報的話，就不能打
        guard preferences.unlockEnabled, preferences.unlockMode == .typePassword, !automation.isPaused(at: Date()), !isCalibrating,
              !(preferences.context.alsoSuspendUnlock && suspension != nil) else { return .cancelled }
        if intent.yieldIfUserTyped(keyCount: ScreenSession.keyCount) { return .userIsTyping }
        // 外接螢幕晚亮時，手錶可能比預期晚開始
        if !stoppedForWatch, WatchUnlockState.isInProgress == true { return .watchIsUnlocking }
        return nil
    }

    /// Presence 送出的按鍵也會算進系統的按鍵次數，要扣掉，否則下次會以為是你在打字。
    /// 剛送出時最後幾下可能還沒算進去，隔一下再扣一次。
    private func ignoreOwnKeys() {
        intent.ignoreOwnKeys(upTo: ScreenSession.keyCount)
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            intent.ignoreOwnKeys(upTo: ScreenSession.keyCount)
        }
    }

    /// 連續失敗停用之後，你自己解鎖了：在背景看一次存著的密碼還對不對。
    /// 對就恢復，不對才請你重新輸入，不用自己去設定裡找。
    private func recheckPassword() {
        guard automation.isBlockedByFailures, case .success(let password) = PasswordStore.read(allowUI: false),
              automation.beginPasswordRecheck(at: Date()) else { return }
        Task {
            let isCorrect = await PasswordStore.verifyInBackground(password)
            switch automation.didRecheckPassword(isCorrect: isCorrect, at: Date()) {
            case .resumed: log.add(.info, String(localized: "密碼沒問題，已恢復自動解鎖"))
            case .passwordChanged: Notifier.post(.passwordChanged, String(localized: "登入密碼好像改過了，請打開 Presence 重新輸入"))
            case nil: break
            }
        }
    }

    // MARK: - 螢幕鎖定、開關與睡眠

    private func handleSession(_ event: ScreenSession.Event) {
        let t = Date()

        switch event {
        case .unlocked:
            didUnlock(at: t)
        case .locked:
            ScreenControl.releaseDisplayAwake()
            intent.reset()
            passwordFieldHasLeftover = false
            if !session.isDisplayAsleep { intent.watchKeys(from: ScreenSession.keyCount) }
            // 上次自動解鎖到此為止：馬上自己鎖、自己解的話，不能又記成自動解鎖
            lastAutoUnlockAt = nil
            // 很久以前送出、一直沒鎖上的那次，跟現在這次鎖定無關（多半是你自己鎖的），不能記成「你離開了」
            if let report = lockReport, t.timeIntervalSince(report.sentAt) > Self.lockReportLifetime {
                clearLockFailure()
                lockReport = nil
            }
            // Presence 送出的鎖定由 didLock 記錄；剛記過的不要再記一筆
            if !pollLock(), lastLockAt.map({ t.timeIntervalSince($0) >= 5 }) ?? true {
                lockCorrection.didLockManually()
                log.add(.locked, String(localized: "螢幕已鎖定"))
            }
            pushLinkStatusIfChanged()
        case .displayWoke:
            // Presence 自己叫醒的不算：那不代表有人坐在電腦前
            displayWokenByUser = !ScreenControl.didWakeDisplay(at: t)
            guard session.isLocked else { break }
            intent.watchKeys(from: ScreenSession.keyCount)
            if displayWokenByUser, attempt == nil { beginIntent(.displayWoke) }
            evaluateUnlock()
        case .displaySlept:
            displayWokenByUser = false
            intent.reset()
            passwordFieldHasLeftover = false
        case .systemWillSleep:
            cancelIntent()
            // 睡眠前後的訊號都不可信，要重新收集
            group.reset(at: t)
        case .systemDidWake:
            group.reset(at: t)
            // 醒來時可能換了地方。無線網路要幾秒才連上，所以 5 秒後再查一次
            Task {
                await refreshNetwork()
                try? await Task.sleep(for: .seconds(5))
                await refreshNetwork()
            }
        case .sessionResigned:
            cancelIntent()
        case .sessionActivated:
            break
        }
    }

    private func didUnlock(at t: Date) {
        let byUs = isUnlocking || (lastAutoUnlockAt.map { t.timeIntervalSince($0) < 10 } ?? false)
        // Presence 還在等的時候解開的：Apple Watch 或 Touch ID
        let bySystem = !byUs && attempt != nil
        let automatically = byUs || bySystem
        let isAway = group.presence.isAway

        trace?.mark(.unlocked, at: t)
        if automatically { trace?.outcome = byUs ? .unlocked : .unlockedBySystem }
        // 很久以前那次回來的經過，跟現在手動解鎖無關
        let isRecent = trace?.startedAt.map { t.timeIntervalSince($0) <= 120 } ?? false
        let passed = takeTrace()
        let history = automatically || isRecent ? passed : nil

        automation.screenDidUnlock()
        intent.reset()
        passwordFieldHasLeftover = false
        // 已經解開了，不用再等手機連上重試；留著的話，你接著自己鎖定、手機剛好連上，會馬上又被解開
        lastUnconfirmedAt = nil
        lastPhoneProblem = nil
        lockOwed = false
        lockReport = nil
        lockWatch?.cancel()
        cancelPendingLock()
        clearLockFailure()
        missed.didUnlock(automatically: automatically, at: t)
        updateMissedUnlock(at: t)
        Notifier.remove(.locked)
        Notifier.remove(.unlockProblem)
        if lockedByPresence {
            lockedByPresence = false
            if let name = preferences.shortcutOnReturn { ShortcutsRunner.run(name) }
            askForNotificationsOnce()
        }
        if automatically {
            // 你可能還沒坐下：別讓螢幕馬上因為閒置變暗又鎖住
            ScreenControl.keepDisplayAwake(for: 60)
        }
        broadcast(isAway && !automatically ? .unlockedWhileAway : .unlocked)

        if byUs {
            log.add(.unlocked, String(localized: "你回來了，已自動解鎖"), trace: history)
            EventScript.run(.unlocked, rssi: strongestRSSI)
        } else if bySystem {
            log.add(.unlocked, String(localized: "你回來了，已由 Apple Watch 或 Touch ID 解鎖"), trace: history)
            EventScript.run(.unlocked, rssi: strongestRSSI)
        } else if isAway, hasDevices {
            // 可能是你自己用 Touch ID 解鎖、只是裝置訊號太弱，也可能是別人，所以只陳述事實
            someoneUnlockedWhileAway = true
            log.add(.intruded, String(localized: "手動解鎖（當時你的裝置不在附近）"), trace: history)
            EventScript.run(.intruded, rssi: strongestRSSI)
            if preferences.capturePhotoOnIntrusion { captureIntrusionPhoto() }
        } else {
            log.add(.manualUnlock, String(localized: "手動解鎖"), trace: history)
        }

        if let suggestion = lockCorrection.didUnlock(
            manually: !automatically,
            lockThresholds: Dictionary(preferences.devices.map { ($0.id, $0.lockRSSI) }, uniquingKeysWith: { first, _ in first }),
            signalTimeout: preferences.signalTimeout, at: t) {
            lockAdjustment = .asking(suggestion)
        }
        if !automatically { recheckPassword() }
        if automatically {
            showWelcomeBack(absence: absence.duration(at: t), someoneUnlocked: someoneUnlockedWhileAway)
        }
        // 裝置還不在附近時，這次離開還沒結束：可能是別人解開的
        if automatically || !isAway {
            absence.clear()
            someoneUnlockedWhileAway = false
        }
        if mediaPausedByUs {
            mediaPausedByUs = false
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                MediaControl.play()
            }
        }
    }

    // MARK: - 剛回來的那一小句

    /// iPhone 重新連上通常要一兩秒。回來不到這麼久就說「iPhone 沒連上」，多半是說早了。
    private static let reconnectGrace: TimeInterval = 5

    private func showWelcomeBack(absence: TimeInterval?, someoneUnlocked: Bool) {
        guard !Demo.isActive, let absence, absence >= WelcomeBack.minimumAbsence else { return }
        let arrivedLongEnough = lastArrivedAt.map { Date().timeIntervalSince($0) >= Self.reconnectGrace } ?? true
        Task {
            // 等桌面出來再顯示
            try? await Task.sleep(for: .milliseconds(400))
            async let usesMicrophone = MicrophoneUse.isActive()
            async let presentingApp = PresentationDetector.presentingAppInBackground()
            let isBusy = await (usesMicrophone, presentingApp)
            let battery = PowerSource.battery
            var context = WelcomeBack.Context()
            context.absence = absence
            context.unlockedOnReturn = true
            context.isUnlocked = ScreenSession.queryLocked() == false
            context.isSharingScreen = isBusy.0 || isBusy.1 != nil || isPresenting || CGDisplayIsInMirrorSet(CGMainDisplayID()) != 0
            context.someoneUnlockedWhileAway = someoneUnlocked
            context.battery = battery?.level
            context.onACPower = PowerSource.isOnACPower
            context.phoneMissing = arrivedLongEnough && link.isMissingCompanion
            if let message = WelcomeBack.decide(context) { show(message) }
        }
    }

    private func show(_ message: WelcomeBack) {
        welcomeBack = message
        onWelcomeBack?(message)
        Task {
            try? await Task.sleep(for: .seconds(4))
            if welcomeBack == message { welcomeBack = nil }
        }
    }

    // MARK: - iPhone 與 Apple Watch

    /// 給 iPhone／手錶看的狀態。
    var linkStatus: LinkStatus {
        var result = LinkStatus(
            macName: Self.macName,
            presence: status.macPresence,
            summary: statusLine,
            detail: statusDetail,
            locked: ScreenSession.queryLocked() == true,
            pausedUntil: isPaused ? automation.pausedUntil : nil,
            presenter: preferences.allowPresenter ? (isPresenting ? .presenting : .enabled) : .disabled,
            frontApp: front.name,
            frontAppPresents: front.presents,
            presentationStartedAt: isPresenting ? presentationStartedAt : nil,
            presentationMinutes: isPresenting ? presentationMinutes : nil,
            pointer: preferences.allowPresenter ? true : nil,
            screenAspect: preferences.allowPresenter ? pointerScreenAspect : nil,
            highlighter: preferences.allowPresenter ? true : nil,
            volume: preferences.allowPresenter ? SystemVolume.current : nil,
            remoteInput: remoteInputSupport.rawValue
        )
        result.mac = macInfo
        result.notice = linkNotice?.rawValue
        return result
    }

    /// 要提醒手機的事，一次一件；沒鎖上比較要緊。
    private var linkNotice: LinkNotice? {
        if lockFailed { return .lockFailed }
        return pausedAway.isActive ? .pausedAway : nil
    }

    /// 手機主畫面顯示的基本資訊：電量、今天在座多久、上次鎖定與解鎖的時間。
    private var macInfo: MacInfo {
        let t = Date()
        let battery = Demo.isActive ? (level: 82, charging: false) : PowerSource.battery
        return MacInfo(
            battery: battery?.level,
            charging: battery?.charging,
            deskSecondsToday: Int(deskTime.total(on: t, calendar: .current, now: t)),
            lastLockedAt: log.entries.last { $0.kind == .locked }?.date,
            lastUnlockedAt: log.entries.last { $0.kind == .unlocked || $0.kind == .manualUnlock }?.date
        )
    }

    /// `statusLine` 的結構化版本：手機與手錶用自己的語言組出同一句（見 PresenceLink 的 `StatusDetail`）。
    var statusDetail: StatusDetail {
        let rssi = strongestRSSI
        let subject = preferences.devices.count == 1 ? [preferences.devices[0].displayName] : []
        switch status {
        case .needsDevice: return StatusDetail(kind: .needsDevice)
        case .bluetoothUnavailable: return StatusDetail(kind: .bluetoothOff)
        case .paused: return StatusDetail(kind: .paused, devices: subject, rssi: rssi)
        case .presenting: return StatusDetail(kind: .presenting, devices: subject, rssi: rssi)
        case .suspended(let reason, let unlockToo):
            let suspension: StatusDetail.Suspension = switch reason {
            case .presenting(let app): .presenting(app: app)
            case .trustedNetwork(let name): .trustedNetwork(name: name)
            case .onACPower: .onACPower
            case .outsideSchedule: .outsideSchedule
            }
            return StatusDetail(kind: .suspended, suspension: suspension, suspendsUnlock: unlockToo)
        case .lockPending(let active): return StatusDetail(kind: active ? .lockPendingActive : .lockPending, devices: subject, rssi: rssi)
        case .waiting: return StatusDetail(kind: .waiting, devices: subject, rssi: rssi)
        case .near: return StatusDetail(kind: .near, devices: nearDeviceNames, rssi: rssi)
        case .leaving(let remaining):
            return StatusDetail(kind: .leaving, devices: subject, rssi: rssi, leavingSeconds: Int(remaining.rounded(.up)))
        case .away(.weakSignal): return StatusDetail(kind: .awayWeak, devices: subject, rssi: rssi)
        case .away(.signalLost): return StatusDetail(kind: .awayLost, devices: subject, rssi: rssi)
        }
    }

    /// 允許簡報遙控時才告訴手機 Mac 正在使用哪個 App（按鍵會送到那裡）。
    /// 只算一般的 App：關掉 Keynote 文件後，系統的背景程式（storeuid）曾短暫被當成最前面的 App（2026-10-16 實測）。
    private var front: (name: String?, presents: Bool?) {
        guard preferences.allowPresenter || preferences.allowRemoteInput, let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy == .regular else { return (nil, nil) }
        return (app.localizedName, app.bundleIdentifier.map(PresenterKeys.presentationApps.contains) ?? false)
    }

    /// 做不成時回傳原因，跟著回覆送回 iPhone 或手錶。
    private func handleRemote(_ command: LinkCommand) -> CommandRefusal? {
        defer { pushLinkStatusIfChanged() }
        switch command {
        case .lock:
            lockByHand(.remote)
        case .pause(let minutes):
            pause(for: TimeInterval(max(1, min(minutes, 24 * 60)) * 60))
        case .resume:
            resume()
        case .presenter, .goToSlide:
            if let refusal = presenterRefusal { return refusal }
            if !isPresenting { beginPresentation() }
            // 換頁了，螢光筆畫的線不該留在新的那一頁上
            PointerOverlay.shared.clearInk()
            if case .presenter(let action) = command { PresenterKeys.press(action) }
            if case .goToSlide(let slide) = command { Task { await PresenterKeys.goTo(slide: slide) } }
        case .presentation(let active):
            guard preferences.allowPresenter else { return .presenterNotAllowed }
            if active { beginPresentation() } else { endPresentation() }
        case .presentationTimer(let startedAt, let minutes):
            guard preferences.allowPresenter else { return .presenterNotAllowed }
            presentationStartedAt = startedAt
            presentationMinutes = minutes.map { max(1, min($0, 24 * 60)) }
        case .volume(let change):
            // 不送按鍵，不需要輔助使用權限
            guard preferences.allowPresenter else { return .presenterNotAllowed }
            guard SystemVolume.change(change) else { return .volumeNotAdjustable }
        case .remoteInput(let active):
            // 能不能用由 `LinkStatus.remoteInput` 告訴手機，這裡只是開始或結束
            if active, preferences.allowRemoteInput { beginRemoteInput() }
            if !active { endRemoteInput() }
        case .hello, .status, .confirm:
            break
        }
        return nil
    }

    // MARK: - 簡報

    /// 送按鍵前的檢查：沒允許、沒有輔助使用權限、或螢幕鎖著就不送。
    private var presenterRefusal: CommandRefusal? {
        guard preferences.allowPresenter else { return .presenterNotAllowed }
        guard Accessibility.isTrusted else {
            accessibilityGranted = false
            return .noAccessibility
        }
        // 狀態不明也當作鎖著：寧可不翻頁，也不要把按鍵打進登入畫面
        guard ScreenSession.queryLocked() == false, !ScreenSession.loginWindowIsFrontmost else { return .screenLocked }
        return nil
    }

    /// 簡報模式最長暫停多久：忘了結束也不會一直不鎖。
    private static let presentationLimit: TimeInterval = 3 * 3600

    /// 正在從 iPhone 或手錶簡報：暫停是簡報開始時設的，而且還沒結束。手動恢復或改暫停時間就不算了。
    var isPresenting: Bool {
        guard let until = presentingUntil else { return false }
        return automation.pausedUntil == until && now < until
    }

    /// 已經在簡報（例如手機重新打開簡報畫面）就只延長時間，不重複記錄。
    private func beginPresentation() {
        cancelIntent()
        let alreadyPresenting = isPresenting
        let until = Date().addingTimeInterval(Self.presentationLimit)
        automation.pause(until: until)
        presentingUntil = until
        now = Date()
        if !alreadyPresenting {
            presentationStartedAt = Date()
            presentationMinutes = nil
            log.add(.info, String(localized: "開始簡報，暫停自動鎖定與解鎖（最多 3 小時）"))
        }
    }

    /// 雷射筆、聚光燈與螢光筆：要允許簡報遙控，螢幕鎖著時不畫。
    private func showPointer(_ update: PointerUpdate) {
        guard preferences.allowPresenter, ScreenSession.queryLocked() != true else {
            PointerOverlay.shared.dismiss()
            return
        }
        if update.mode != .hidden, !isPresenting { beginPresentation() }
        PointerOverlay.shared.show(update)
    }

    /// 要畫雷射筆的螢幕寬高比（手機上的觸控區照這個比例），幾秒才重新查一次。
    private var pointerScreenAspect: Double {
        if let cached = screenAspectCache, Date().timeIntervalSince(cached.at) < 5 { return cached.aspect }
        let frame = PointerOverlay.targetScreen().frame
        let aspect = frame.height > 0 ? Double(frame.width / frame.height) : 16.0 / 9
        screenAspectCache = (aspect, Date())
        return aspect
    }

    private func endPresentation() {
        guard isPresenting else { return }
        presentingUntil = nil
        presentationStartedAt = nil
        presentationMinutes = nil
        PointerOverlay.shared.dismiss()
        automation.pause(until: nil)
        now = Date()
        log.add(.info, String(localized: "結束簡報，恢復自動鎖定與解鎖"))
    }

    // MARK: - 觸控板與鍵盤

    private var remoteInputSupport: RemoteInputSupport {
        guard preferences.allowRemoteInput else { return .disabled }
        return accessibilityGranted ? .enabled : .noAccessibility
    }

    /// 最後一次操作後這麼久內不自動鎖定：坐在沙發上用手機操作接電視的 Mac，訊號弱也不該被鎖。
    /// 手機放下、人走掉，過了這段時間就恢復。
    private static let remoteInputPause: TimeInterval = 120

    private func beginRemoteInput() {
        guard !remoteInputActive else { return }
        remoteInputActive = true
        log.add(.info, String(localized: "iPhone 開始用觸控板與鍵盤操作這台 Mac"))
    }

    /// 關掉畫面或斷線：放開按著的鍵，恢復自動鎖定。
    private func endRemoteInput() {
        remoteInput.reset()
        guard remoteInputActive else { return }
        remoteInputActive = false
        remoteInputChecked = nil
        if let until = remoteInputPausedUntil, automation.pausedUntil == until {
            // 游標在動時藍牙不掃描（`yieldRadio`），訊號可能斷了好一陣子。馬上恢復的話，
            // 人坐在電腦前也會被當成離開而鎖定：多留幾秒，等掃描恢復、收到新訊號再判斷
            automation.pause(until: Date().addingTimeInterval(Self.scanRecovery))
            now = Date()
        }
        remoteInputPausedUntil = nil
        log.add(.info, String(localized: "iPhone 結束操作這台 Mac"))
    }

    /// 拖曳到一半螢幕鎖了、或允許被關掉：手機這時送不出「放開」，Mac 也收不到下一筆事件來發現，
    /// 滑鼠鍵會一直按到解鎖後。每秒看一次，有鍵按著才檢查。
    private func releaseRemoteButtonsIfBlocked() {
        guard remoteInput.isHolding else { return }
        guard preferences.allowRemoteInput, Accessibility.isTrusted,
              ScreenSession.queryLocked() == false, !ScreenSession.loginWindowIsFrontmost else {
            remoteInputChecked = nil
            remoteInput.reset()
            return
        }
    }

    /// 只有移動和捲動時，檢查的結果可以沿用一下（一秒幾十筆）；按鍵、打字、點擊每一筆都重新檢查，
    /// 寧可不送，也不要打進登入畫面。
    private func remoteInputIsAllowed(for events: [InputEvent]) -> Bool {
        let harmless = events.allSatisfy {
            switch $0 {
            case .move, .scroll, .scrollEnded, .stopScrolling: true
            default: false
            }
        }
        if harmless, let checked = remoteInputChecked, Date().timeIntervalSince(checked) < 0.25 { return true }
        guard preferences.allowRemoteInput, Accessibility.isTrusted,
              ScreenSession.queryLocked() == false, !ScreenSession.loginWindowIsFrontmost else {
            remoteInputChecked = nil
            return false
        }
        remoteInputChecked = Date()
        return true
    }

    private func handleRemoteInput(_ events: [InputEvent], sentAt: Date) {
        guard remoteInputIsAllowed(for: events) else {
            remoteInput.reset()
            return
        }
        beginRemoteInput()
        extendRemoteInputPause()
        if events.contains(where: Self.needsSmoothDelivery) {
            bluetooth.yieldRadio(for: Self.radioYield)
        }
        remoteInput.handle(events, sentAt: sentAt)
    }

    /// 停止移動後多久恢復藍牙掃描。
    private static let radioYield: TimeInterval = 3
    /// 結束遠端操作後再暫停多久：要夠掃描恢復（`radioYield`）再收到幾筆訊號。
    private static let scanRecovery: TimeInterval = 10

    /// 游標和捲動才在意封包準不準時；打字晚幾十毫秒感覺不出來。
    private static func needsSmoothDelivery(_ event: InputEvent) -> Bool {
        switch event {
        case .move, .scroll: true
        default: false
        }
    }

    private func extendRemoteInputPause() {
        let until = Date().addingTimeInterval(Self.remoteInputPause)
        if let current = automation.pausedUntil, current != remoteInputPausedUntil {
            // 使用者自己暫停或正在簡報，時間比較長：不要蓋掉
            if current > until { return }
        } else if let mine = remoteInputPausedUntil, until.timeIntervalSince(mine) < 5 {
            return // 一秒幾十筆，過幾秒才延長一次
        }
        automation.pause(until: until)
        remoteInputPausedUntil = until
        now = Date()
    }

    /// 狀態有實質改變才推送（訊號強度每秒都在變，不算）。
    private func pushLinkStatusIfChanged() {
        // 沒有手機或手錶在聽：不必每秒組一次狀態（要問音量、電量、最前面的 App）。它們連上時會拿到最新的
        guard link.hasListeners else {
            lastLinkSignature = ""
            return
        }
        let signature = signature(of: linkStatus)
        guard signature != lastLinkSignature else { return }
        lastLinkSignature = signature
        link.broadcast()
    }

    /// 帶著事件推送。記下這次的內容，免得下一秒又推一次一樣的。
    private func broadcast(_ event: LinkEvent) {
        if link.hasListeners { lastLinkSignature = signature(of: linkStatus) }
        link.broadcast(event: event)
    }

    private func signature(of s: LinkStatus) -> String {
        [s.presence.rawValue, "\(s.locked)", "\(s.pausedUntil?.timeIntervalSince1970 ?? 0)", "\(nearDeviceNames)",
         s.presenter?.rawValue ?? "", s.frontApp ?? "", "\(s.presentationStartedAt?.timeIntervalSince1970 ?? 0)",
         "\(s.presentationMinutes ?? 0)", s.volume.map { "\($0.level)\($0.muted)\($0.adjustable)" } ?? "",
         s.remoteInput ?? "", s.notice ?? ""]
            .joined(separator: "|")
    }

    private func captureIntrusionPhoto() {
        Task {
            guard let url = await CameraCapture.capturePhoto() else {
                log.add(.warning, String(localized: "拍照存證失敗：沒有相機權限或相機無法使用"))
                return
            }
            log.add(.intruded, String(localized: "已拍下解鎖當下的照片"), attachment: url)
            Notifier.post(.unlockedWhileAway, String(localized: "你不在時這台 Mac 被手動解鎖了，已拍下照片"), button: .lockNow)
        }
    }

    private func handleAvailability(_ availability: BluetoothMonitor.Availability) {
        if availability == .poweredOn {
            if bluetoothWasUnavailable { log.add(.info, String(localized: "藍牙已恢復")) }
            bluetoothWasUnavailable = false
            return
        }
        guard availability != .unknown, availability != .resetting else { return }
        group.reset(at: Date())
        if !bluetoothWasUnavailable {
            bluetoothWasUnavailable = true
            log.add(.warning, String(localized: "藍牙\(availability.description)。收不到訊號超過逾時時間後會自動鎖定。"))
        }
    }

    private func noteSuspensionChange() {
        let current = suspension
        guard current != lastSuspension else { return }
        if let current {
            log.add(.info, Status.suspended(current, unlockToo: preferences.context.alsoSuspendUnlock).title)
        } else if let previous = lastSuspension {
            let what = switch previous {
            case .presenting(let app): String(localized: "「\(app)」結束播放")
            case .trustedNetwork(let name): String(localized: "離開「\(name)」")
            case .onACPower: String(localized: "拔掉電源")
            case .outsideSchedule: String(localized: "進入設定的時段")
            }
            log.add(.info, String(localized: "\(what)，恢復自動鎖定"))
        }
        lastSuspension = current
    }

    private func warnOnce(_ message: String) {
        guard !warnedMissingPassword else { return }
        warnedMissingPassword = true
        log.add(.warning, message)
    }

    private func apply(changesFrom old: Preferences) {
        if preferences.devicePolicy != old.devicePolicy {
            group.policy = preferences.devicePolicy
        }
        let proximity = preferences.proximityByDevice
        if proximity != old.proximityByDevice {
            group.configure(proximity, now: Date())
        }
        let ids = Set(preferences.devices.map(\.id))
        if ids != Set(old.devices.map(\.id)) {
            bluetooth.targets = ids
            for id in samples.keys where !ids.contains(id) { samples[id] = nil }
            for id in smoothed.keys where !ids.contains(id) { smoothed[id] = nil }
        }
        if preferences.activeMode != old.activeMode {
            bluetooth.activeMode = preferences.activeMode
        }
        if preferences.lockHotKey != old.lockHotKey {
            registerHotKey()
        }
    }

    private func registerHotKey() {
        // 示範模式不搶真正的快捷鍵
        if Demo.isActive { return }
        hotKeyConflict = !HotKeyCenter.shared.register(preferences.lockHotKey)
        if hotKeyConflict, let key = preferences.lockHotKey {
            log.add(.warning, String(localized: "快捷鍵 \(key.display) 已被其他 App 使用，請換一組"))
        }
    }

    /// 依系統語言格式化時間長度，例如「1 小時 30 分鐘」、「1 hr, 30 min」。
    static func describe(_ duration: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = duration < 60 ? [.second] : [.hour, .minute]
        formatter.unitsStyle = .short
        return formatter.string(from: duration) ?? ""
    }

    /// 依系統語言串接名稱，例如「Weichung和Apple Watch」、「Weichung and Apple Watch」。
    static func list(_ names: [String]) -> String {
        ListFormatter.localizedString(byJoining: names)
    }
}

// MARK: - 示範模式

#if DEBUG
extension AppModel {
    /// 示範模式的 start()：假裝置、模擬訊號，不碰藍牙、螢幕、鑰匙圈與登入項目（見 Demo）。
    func startDemo() {
        Self.current = self
        let t = Date()
        ScreenSession.demoLocked = false
        log.seedDemo(Demo.logEntries(now: t))
        deskTime = Demo.deskTime(now: t)
        refreshStatus()

        bluetooth.onSample = { [weak self] id, rssi, date in self?.handleSample(id, rssi, at: date) }
        bluetooth.startDemo(Demo.nearby)
        session.onEvent = { [weak self] event in self?.handleSession(event) }
        link.statusProvider = { [weak self] in self?.linkStatus ?? LinkStatus(macName: "Mac", presence: .waiting, summary: "", locked: false) }
        link.startDemo(devices: Demo.pairedDevices, connected: [Demo.pairingID: "iPhone"])

        // 訊號圖先填上過去 3 分鐘一直坐在座位上的訊號；濾波線和真的一樣取最近 4 秒的中位數
        for device in preferences.devices {
            let raw = stride(from: Self.historyDuration, to: 0, by: -1).map {
                RSSIPoint(date: t.addingTimeInterval(-$0), rssi: Demo.pastRSSI(for: device.id, secondsAgo: $0) + Int.random(in: -5...5))
            }
            samples[device.id] = raw
            smoothed[device.id] = raw.indices.map { i in
                let window = raw[max(0, i - 3)...i].map(\.rssi).sorted()
                return RSSIPoint(date: raw[i].date, rssi: window[(window.count - 1) / 2])
            }
        }
        // 用這三分鐘的訊號把判斷引擎餵熟，一打開就是「在附近」，不用先看幾秒「等待訊號」
        group.reset(at: t.addingTimeInterval(-Self.historyDuration))
        for i in 0..<Int(Self.historyDuration) {
            for device in preferences.devices {
                guard let point = samples[device.id]?[i] else { continue }
                _ = group.record(device: device.id, rssi: point.rssi, at: point.date)
                _ = group.tick(at: point.date)
            }
        }
        applyDemoCase(at: t)
        if Demo.isSnapshotting { return startDemoClock(from: t) }

        // -PresenceDemoWindowSize 1000x720：截圖用的視窗大小（點）
        if let size = Demo.windowSize {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
                window.setContentSize(size)
                window.center()
                // 截圖要作用中的樣子：背景啟動的 App 系統不一定讓它到前景，再要求一次
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                // 「靠近感應」頁的名稱欄位會自動取得焦點、文字反白；改讓側邊欄取得焦點（選取的項目才是藍色）
                func sidebar(in view: NSView) -> NSTableView? {
                    if let table = view as? NSTableView { return table }
                    return view.subviews.lazy.compactMap(sidebar(in:)).first
                }
                window.makeFirstResponder(window.contentView.flatMap(sidebar(in:)))
            }
        }

        // -PresencePointerDemo spotlight|laser|highlighter：照固定路線走一遍，錄影檢查效果（見 PointerOverlay.runDemo）
        if let name = UserDefaults.standard.string(forKey: "PresencePointerDemo") {
            let mode: PointerUpdate.Mode = switch name {
            case "laser": .laser
            case "highlighter": .highlighter
            default: .spotlight
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                await PointerOverlay.shared.runDemo(mode)
            }
        }
        startDemoClock(from: t)
    }

    /// 停在 `-PresenceDemoCase` 指定的狀態。
    private func applyDemoCase(at t: Date) {
        switch Demo.demoCase {
        case .paused:
            automation.pause(until: t.addingTimeInterval(3600))
        case .lockFailed:
            lockFailed = true
        case .correction:
            // 走一次真的判斷：剛自動鎖定，10 秒後就被手動解開
            var correction = LockCorrection()
            correction.didLock(reason: .weakSignal, readings: [Demo.iPhoneID: -80], at: t.addingTimeInterval(-10))
            let thresholds = Dictionary(uniqueKeysWithValues: preferences.devices.map { ($0.id, $0.lockRSSI) })
            if let suggestion = correction.didUnlock(manually: true, lockThresholds: thresholds,
                                                     signalTimeout: preferences.signalTimeout, at: t) {
                lockAdjustment = .asking(suggestion)
            }
        case .missed:
            updateMissedUnlock(at: t)
        case .welcome:
            Task {
                try? await Task.sleep(for: .seconds(1))
                show(.away(23 * 60))
            }
        case .near, .leaving, .confirming, .away, .setup, nil:
            break
        }
        now = t
    }

    /// 每秒更新，加上模擬訊號。
    private func startDemoClock(from t: Date) {
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.tick()
            }
        }
        // 模擬訊號：手機大約每秒一筆，手錶比較稀疏
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int.random(in: 600...1100)))
                guard let self else { return }
                let elapsed = Date().timeIntervalSince(t)
                for device in preferences.devices where device.id == Demo.iPhoneID || Bool.random() {
                    if let rssi = Demo.targetRSSI(for: device.id, elapsed: elapsed) {
                        bluetooth.demoSample(device.id, rssi: rssi + Int.random(in: -4...4))
                    }
                }
                // 還沒選裝置時沒有訊號要判斷，只讓附近的清單保持是新的
                if !hasDevices {
                    for device in Demo.nearby { bluetooth.demoSample(device.id, rssi: device.rssi + Int.random(in: -2...2)) }
                }
            }
        }
    }

    /// 示範模式的自動解鎖：假裝 iPhone 加密確認後解開。
    private func demoUnlock() {
        automation.didAttemptUnlock(at: Date())
        isConfirmingPresence = true
        Task {
            try? await Task.sleep(for: .milliseconds(1200))
            isConfirmingPresence = false
            guard session.isLocked, group.canUnlock else { return }
            trace?.mark(.phoneAnswered, at: Date())
            isUnlocking = true
            ScreenSession.demoLocked = false
            session.refresh()
            isUnlocking = false
            lastAutoUnlockAt = Date()
            automation.unlockSucceeded()
        }
    }
}
#endif

private extension Presence {
    var isAway: Bool {
        if case .away = self { return true }
        return false
    }
}
