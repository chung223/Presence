@preconcurrency import CoreBluetooth // 回呼都在主執行緒（queue: nil），CBPeripheral 沒標 Sendable
import Foundation
import Observation

/// iPhone 與 Apple Watch 用來連 Mac 上的 Presence。
///
/// - `keepConnected = true`（iPhone）：一直保持連線以接收 Mac 的通知；斷線時向系統登記待命連線，
///   Mac 回到範圍內就會自動連上，系統也會在背景叫醒 App。
/// - `keepConnected = false`（手錶）：用完就斷。Mac 當週邊同時只接受一台連線，要把連線讓回給 iPhone。
///
/// 連上後先送 hello：Mac 用同一把金鑰回覆，才算確認是自己配對的那台 Mac。
@MainActor
@Observable
public final class LinkCentral: NSObject {
    public enum State: Equatable, Sendable {
        case notPaired, bluetoothOff, unauthorized, idle, searching, connecting, connected
    }

    public enum Failure: Error, Equatable, Sendable {
        case notPaired, bluetoothUnavailable, unauthorized, timeout, rejected

        public var message: String {
            switch self {
            case .notPaired: String(localized: "還沒有配對 Mac", bundle: .module)
            case .bluetoothUnavailable: String(localized: "藍牙沒有開啟", bundle: .module)
            case .unauthorized: String(localized: "沒有藍牙權限", bundle: .module)
            case .timeout: String(localized: "連不上 Mac，請確認 Mac 在附近、Presence 正在執行", bundle: .module)
            case .rejected: String(localized: "Mac 沒有接受這個指令", bundle: .module)
            }
        }
    }

    public private(set) var state: State = .notPaired {
        didSet {
            guard state != oldValue else { return }
            LinkLog.write("[\(deviceName)] 連線狀態：\(oldValue) → \(state)")
            onStateChange?(state)
        }
    }
    public private(set) var status: LinkStatus?
    public private(set) var lastUpdate: Date?
    /// 剛斷線、正在自己連回來（最多 4 秒）。畫面不要停用按鈕、不要說連不上，按下的指令連回來後照做。
    public private(set) var isRecovering = false
    /// 可以操作：已連線，或剛斷線正在連回來。
    public var usable: Bool { state == .connected || isRecovering }
    /// 連不上的原因；連上就清掉。nil 是還在試、還不知道原因。
    public private(set) var problem: LinkProblem? {
        didSet {
            guard problem != oldValue, let problem else { return }
            LinkLog.write("[\(deviceName)] 連不上的原因：\(problem)")
        }
    }
    /// 從什麼時候開始連不上：斷線的時間；打開 App 還沒連上過，就是開始連的時間。連著（或手錶用完放掉）是 nil。
    public private(set) var lostAt: Date?
    /// 觸控板用到一半斷線、正在自己連回來：這段時間打的字先留著，連回來再送（見 `InputRelay`）。
    public private(set) var inputOnHold = false
    /// 斷線太久、留著的字丟掉了幾次。手機上的文字框要跟著清掉，不然跟 Mac 上的對不起來。
    public private(set) var droppedInput = 0

    /// 收到有事件的狀態（例如 Mac 已鎖定）時呼叫，用來發通知。
    @ObservationIgnored public var onEvent: ((LinkStatus) -> Void)?
    /// 每次收到狀態都呼叫，用來同步給手錶。等這則回覆的指令會先醒來，才輪到這裡。
    @ObservationIgnored public var onStatus: ((LinkStatus) -> Void)?
    /// 連線狀態改變時呼叫，用來更新小工具。
    @ObservationIgnored public var onStateChange: ((State) -> Void)?

    public var pairing: PairingInfo? {
        didSet {
            guard pairing != oldValue else { return }
            // 換了配對：之前被當成「不是自己的 Mac」的要重新認
            forgetRejected()
            if let oldValue { UserDefaults.standard.removeObject(forKey: Self.unpairedKey(oldValue)) }
            problem = pairing.map { UserDefaults.standard.bool(forKey: Self.unpairedKey($0)) } == true ? .unpairedByMac : nil
            disconnectAll()
            status = nil
            undelivered = []
            state = restingState
            if pairing != nil, keepConnected { connect() }
        }
    }

    public let deviceName: String
    public let keepConnected: Bool

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private let restoreIdentifier: String?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var command: CBCharacteristic?
    /// 雷射筆的位置走這個特徵；舊版 Mac 沒有。
    private var pointerCharacteristic: CBCharacteristic?
    /// 觸控板與鍵盤的事件走這個特徵；舊版 Mac 沒有。
    private var inputCharacteristic: CBCharacteristic?
    @ObservationIgnored private var inputRelay = InputRelay()
    @ObservationIgnored private var inputHoldExpiry: Task<Void, Never>?
    @ObservationIgnored private var inputPump: Task<Void, Never>?
    @ObservationIgnored private var lastInputWrite = Date.distantPast
    /// 最新一筆事件發生的時間，Mac 照這個時間線重播游標。
    @ObservationIgnored private var lastInputEvent = Date.distantPast
    @ObservationIgnored private var lastInputStamp = Date.distantPast
    @ObservationIgnored private var verified = false
    /// 還在查特徵的服務；每一份都查完才訂閱與打招呼。
    @ObservationIgnored private var discovering: Set<ObjectIdentifier> = []
    /// 這一輪送過的打招呼（沒回覆會再送一次），回覆對得上任何一個就算驗證過。
    @ObservationIgnored private var helloIDs: Set<UUID> = []
    /// 之前驗證過的那台連續退回打招呼幾次；連上就歸零。
    @ObservationIgnored private var helloRejections = 0
    /// 被當成「不是自己的 Mac」的，最近一次的時間與被退回幾次（見 `LinkRecovery.rejectionLifetime`）。
    @ObservationIgnored private var rejectedPeripherals: [UUID: (since: Date, times: Int)] = [:]
    @ObservationIgnored private var rejectionExpiry: Task<Void, Never>?
    /// 正在送、等回覆的指令。
    @ObservationIgnored private let outbox = LinkOutbox()
    /// 這次斷線後搜尋落空了幾次（見 `LinkRecovery.rescanDelay`）；連上就歸零。
    @ObservationIgnored private var emptyScans = 0
    /// 系統重新啟動 App 時交還了一個還在跑的搜尋。
    @ObservationIgnored private var restoredScan = false
    /// 使用者剛打開 App、正在等畫面連上：第一次嘗試不等滿 3 秒就搜尋（`LinkRecovery.eagerScanDelay`）。
    @ObservationIgnored private var eagerScan = false
    /// 待命連線等太久就另外搜尋（見 `LinkRecovery`）。
    @ObservationIgnored private var reconnectWatch: Task<Void, Never>?
    /// 藍牙連上了卻一直沒驗證完（查服務、訂閱、打招呼任何一步卡住）就斷掉重來。
    @ObservationIgnored private var prepareWatch: Task<Void, Never>?
    /// 待命連線還掛著，同時在搜尋 Mac。
    @ObservationIgnored private var fallbackScan = false
    /// 這次斷線後，搜尋到 Mac 而取消重連了幾次；連上就歸零。
    @ObservationIgnored private var restarts = 0
    /// 自己取消的待命連線：系統回報的那一次斷線不用處理。
    @ObservationIgnored private var cancelledPending: [UUID: Int] = [:]
    /// 搜尋到不是記住的那台：先等一下，看自己的 Mac 會不會也出現。
    @ObservationIgnored private var candidate: CBPeripheral?
    @ObservationIgnored private var candidateWait: Task<Void, Never>?
    /// 正在試別台時，記住的那台：待命連線一直掛著，它回來就馬上換回去。
    @ObservationIgnored private var standby: CBPeripheral?
    /// 沒有記住的 Mac、只能搜尋時，找多久算「找不到」。
    @ObservationIgnored private var searchWatch: Task<Void, Never>?
    /// 下一次重連要等多久（Presence 沒有開、Mac 不認得）；用過就歸零。
    @ObservationIgnored private var nextDelay: TimeInterval = 0
    /// 待命連線掛了延遲，系統到這個時間才開始連。
    @ObservationIgnored private var backoffEnds: Date?
    private var backingOff: Bool { backoffEnds.map { Date() < $0 } ?? false }
    /// 自己放掉連線、還在等系統回報的時間。
    @ObservationIgnored private var letGoAt: Date?
    /// 按「重新連線」時忘掉的那台；搜尋不到就先接回去，不然會沒有期限地一直搜尋。
    @ObservationIgnored private var forgotten: UUID?
    /// 這條連線上重查了幾次服務都是空的。
    @ObservationIgnored private var serviceRetries = 0
    @ObservationIgnored private var serviceRetry: Task<Void, Never>?
    /// 連續幾次連上了卻沒有 Presence、連續幾次連上了卻驗證不完；連上就歸零。
    @ObservationIgnored private var emptyServiceRounds = 0
    @ObservationIgnored private var stuckRounds = 0
    /// 正在隔久一點再連時，已經因為搜尋到 Mac 而提早連過一次。
    @ObservationIgnored private var skippedBackoff = false
    @ObservationIgnored private var recoveryExpiry: Task<Void, Never>?
    /// 第幾輪驗證（見 `LinkPort`）。
    @ObservationIgnored private(set) var round = 0
    @ObservationIgnored private(set) var relinked = false
    /// 寫出去、還沒收到系統確認的。Mac 拒收時（`didWriteValueFor` 帶錯誤）對得出是哪一筆。
    @ObservationIgnored private var writes = WriteLedger()
    @ObservationIgnored private var stage = Stage.offline
    /// 收到、還沒交給 `onStatus` 與 `onEvent` 的狀態。
    @ObservationIgnored private var undelivered: [LinkStatus] = []
    @ObservationIgnored private var rssiWaiters: [UUID: CheckedContinuation<Int?, Never>] = [:]
    @ObservationIgnored private var reassembler = LinkReassembler()
    @ObservationIgnored private var verifyTimeout: Task<Void, Never>?
    @ObservationIgnored private var idleDisconnect: Task<Void, Never>?

    /// 連線建立到哪一步；寫進紀錄，看得出卡在哪裡。
    private enum Stage: String {
        case offline = "還沒連上"
        case waiting = "等藍牙連上"
        case discovering = "查服務"
        case presence = "等 Presence 準備好"
        case subscribing = "訂閱狀態"
        case greeting = "打招呼"
        case verified = "已驗證"
    }

    #if DEBUG
    /// App Store 截圖用的示範模式：不連藍牙，指令直接改示範狀態。
    @ObservationIgnored private var demo = false
    #endif

    public init(deviceName: String, keepConnected: Bool, restoreIdentifier: String? = nil) {
        self.deviceName = deviceName
        self.keepConnected = keepConnected
        self.restoreIdentifier = restoreIdentifier
        super.init()
        outbox.port = self
    }

    public func start() {
        guard central == nil else { return }
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: false]
        #if os(iOS)
        if let restoreIdentifier { options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier }
        #endif
        central = CBCentralManager(delegate: self, queue: nil, options: options)
    }

    #if DEBUG
    /// 截圖用：不連藍牙，直接顯示給定的狀態（呼叫前不要 `start()`）。
    public func startDemo(pairing: PairingInfo, status: LinkStatus) {
        demo = true
        self.pairing = pairing
        self.status = status
        lastUpdate = Date()
        state = .connected
    }

    /// 宣傳影片用：照腳本換狀態。
    public func updateDemo(_ status: LinkStatus) {
        self.status = status
        lastUpdate = Date()
    }

    /// 看連線各種樣子用：示範模式裡直接指定，不影響手上的狀態。
    public func demoLink(_ state: State, isRecovering: Bool = false, problem: LinkProblem? = nil, lostAt: Date? = nil) {
        self.isRecovering = isRecovering
        self.problem = problem
        self.lostAt = lostAt
        self.state = state
    }

    private func demoReply(to command: LinkCommand) -> LinkStatus {
        var next = status ?? LinkStatus(macName: pairing?.macName ?? "Mac", presence: .near, summary: "", locked: false)
        switch command {
        case .lock: next.locked = true
        case .pause(let minutes):
            next.pausedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
            next.presence = .paused
        case .resume:
            next.pausedUntil = nil
            next.presence = .near
        case .presentation(let active):
            next.presenter = active ? .presenting : .enabled
            next.pausedUntil = active ? Date().addingTimeInterval(3 * 3600) : nil
            next.presence = active ? .paused : .near
            next.presentationStartedAt = active ? (next.presentationStartedAt ?? Date()) : nil
            if !active { next.presentationMinutes = nil }
        case .presentationTimer(let startedAt, let minutes):
            next.presentationStartedAt = startedAt
            next.presentationMinutes = minutes
        case .volume(let change):
            var volume = next.volume ?? MacVolume(level: 0.5, muted: false, adjustable: true)
            switch change {
            case .set(let level): volume = MacVolume(level: level, muted: false, adjustable: true)
            case .step(let up): volume = MacVolume(level: volume.level + (up ? 1 : -1) / 16, muted: false, adjustable: true)
            case .mute(let muted): volume.muted = muted
            }
            next.volume = volume
        case .hello, .status, .confirm, .presenter, .goToSlide, .remoteInput: break
        }
        next.sentAt = Date()
        status = next
        lastUpdate = Date()
        return next
    }
    #endif

    /// 送出指令並等 Mac 回覆最新狀態。還沒連上就等，斷了、不通就修好再送（見 `LinkOutbox`）。
    ///
    /// `request`：同一件事可能從兩條路送到 Mac（手錶經 iPhone 轉送、又自己直接連）時，兩邊給同一個，
    /// 用它的編號與時間，Mac 才認得出是重複的、不會做兩次。平常不用給。
    public func send(_ command: LinkCommand, request: LinkRequest? = nil,
                     timeout: TimeInterval = 10) async -> Result<LinkStatus, Failure> {
        // Mac 已經解除配對：金鑰刪掉了，怎麼送都不會過
        guard pairing != nil, problem != .unpairedByMac else { return .failure(.notPaired) }
        #if DEBUG
        if demo { return .success(demoReply(to: command)) }
        #endif
        start()
        // 藍牙關著或沒權限：馬上說，不要等到時限。還不確定的（剛啟動）照等
        if let failure = LinkRecovery.failure(for: central?.state) { return .failure(failure) }
        idleDisconnect?.cancel()
        let started = Date()
        let delivery = await outbox.deliver(LinkRequest(command, id: request?.id ?? UUID(), sentAt: request?.sentAt ?? started),
                                            timeout: timeout)
        scheduleIdleDisconnect()
        switch delivery.result {
        case .success:
            let times = delivery.attempts > 1 ? "，送了 \(delivery.attempts) 次" : ""
            LinkLog.write("[\(deviceName)] 指令 \(command) 完成（\(Int(Date().timeIntervalSince(started) * 1000)) ms\(times)）")
        case .failure(.timeout):
            LinkLog.write("[\(deviceName)] 指令 \(command) 沒有回覆（送了 \(delivery.attempts) 次，藍牙 \(central?.state.rawValue ?? -1)，\(state)，\(stage.rawValue)）")
            if central?.state != .poweredOn { return .failure(LinkRecovery.failure(for: central?.state) ?? .bluetoothUnavailable) }
        case .failure(let failure):
            LinkLog.write("[\(deviceName)] 指令 \(command) 沒有送成：\(failure)")
        }
        return delivery.result
    }

    var isReady: Bool { state == .connected && verified }

    #if DEBUG
    /// 測試用：待命連線等多久就改用搜尋（正式是 `LinkRecovery.pendingBeforeScan`）。設很短可以逼出搜尋那條路。
    @ObservationIgnored public var pendingBeforeScanForTest: TimeInterval?

    /// 測「回覆掉了」：`-PresenceLinkDropReplies 3` 每三則指令的回覆丟掉一則，當作沒收到。
    /// 紀錄裡應該看到「送了 2 次」，而且 Mac 只做一次。打招呼的回覆不丟。
    @ObservationIgnored private let dropReplies = UserDefaults.standard.integer(forKey: "PresenceLinkDropReplies")
    @ObservationIgnored private var replyCount = 0

    private func dropsForTest(_ status: LinkStatus) -> Bool {
        guard dropReplies > 0, let reply = status.replyTo, !helloIDs.contains(reply) else { return false }
        replyCount += 1
        guard replyCount % dropReplies == 0 else { return false }
        LinkLog.write("[\(deviceName)] 測試：丟掉一則回覆")
        return true
    }

    /// 測重連用：自己把連線斷掉，之後照一般斷線處理。
    public func dropLinkForTest() {
        guard let peripheral, peripheral.state == .connected else { return }
        LinkLog.write("[\(deviceName)] 測試：自己斷線")
        central?.cancelPeripheralConnection(peripheral)
    }
    #endif

    /// App 回到前景，或使用者正在等：還沒連上就不要只等待命連線，馬上搜尋。
    /// `eager` 是使用者剛打開 App：藍牙還沒準備好也先記著，等一下第一次嘗試就直接搜尋。
    public func refresh(eager: Bool = false) {
        guard pairing != nil, !isReady, problem != .unpairedByMac else { return }
        if eager { eagerScan = true }
        guard let central, central.state == .poweredOn else { return }
        // 上一次沒有回應的也再給一次機會
        forgetRejected()
        skippedBackoff = false
        if let peripheral, peripheral.state == .connected {
            // 正在驗證，`prepareWatch` 看著；在等 Presence 準備好的話，不等下一次，現在就再查
            if stage == .presence { queryServices(peripheral) }
            return
        }
        // 剛剛自己放掉的，等系統回報就會重連；現在就搜尋會把馬上要建立的連線打斷
        if let letGoAt, abs(letGoAt.timeIntervalSinceNow) < 3 { return }
        if peripheral != nil, state == .connecting {
            // 待命連線才剛掛上去的話先讓它連（`reconnectWatch` 會接手）；已經等過頭又沒在搜尋才補搜尋。
            // 搜尋落空過、正在等下一次，或是刻意隔久一點才連的話不等了：使用者現在就要用
            if reconnectWatch == nil || emptyScans > 0 || backingOff || (eagerScan && restarts == 0) {
                scanForKnownMac(reason: "還沒連上")
            }
        } else {
            connect()
        }
    }

    /// 使用者按「重新連線」：忘掉記住的那台、從頭搜尋。跟重新配對一樣有效，但配對不動。
    public func repair() {
        guard pairing != nil else { return }
        LinkLog.write("[\(deviceName)] 使用者按了重新連線")
        forgetRejected()
        let own = savedPeripheral ?? forgotten
        if let key = savedPeripheralKey { UserDefaults.standard.removeObject(forKey: key) }
        if let pairing { UserDefaults.standard.removeObject(forKey: Self.unpairedKey(pairing)) }
        disconnectAll()
        forgotten = own
        problem = nil
        connect()
    }

    /// App 進背景時呼叫：還沒連上又剛好沒在搜尋的話，現在開始找。背景裡計時器不會跑，
    /// 不先開始的話只剩待命連線，Mac 的識別碼換過就等不到。也把還沒寫完的紀錄寫完。
    public func enterBackground() {
        defer { LinkLog.flush() }
        guard !isReady else { return }
        switch problem {
        // 找到也不會過，只會一直連上又被退回
        case .unpairedByMac, .notRecognized, .clockSkew: return
        case .macNotFound, .presenceNotRunning, nil: scanForKnownMac(reason: "App 進背景")
        }
    }

    public func disconnectAll() {
        idleDisconnect?.cancel()
        stopWatching()
        restarts = 0
        emptyScans = 0
        helloRejections = 0
        emptyServiceRounds = 0
        stuckRounds = 0
        eagerScan = false
        if let standby { central?.cancelPeripheralConnection(standby) }
        standby = nil
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.stopScan()
        peripheral = nil
        letGoAt = nil
        forgotten = nil
        stage = .offline
        linkLost(willReconnect: false)
        lostAt = nil
        outbox.fail(.timeout)
        if pairing != nil { state = restingState }
    }

    /// 沒有在連的時候該顯示什麼。
    private var restingState: State {
        guard pairing != nil else { return .notPaired }
        switch central?.state {
        case .poweredOff, .unsupported: return .bluetoothOff
        case .unauthorized: return .unauthorized
        default: return .idle
        }
    }

    /// 停掉所有等著做下一步的計時器。
    private func stopWatching() {
        for task in [verifyTimeout, prepareWatch, reconnectWatch, serviceRetry, searchWatch, candidateWait] { task?.cancel() }
        reconnectWatch = nil
        searchWatch = nil
        candidate = nil
        fallbackScan = false
        cancelledPending = [:]
        nextDelay = 0
        backoffEnds = nil
        skippedBackoff = false
    }

    // MARK: - 連線

    private static let serviceUUID = CBUUID(string: LinkIdentifiers.service)

    private var savedPeripheralKey: String? {
        pairing.map { "presence.link.peripheral.\($0.id.uuidString)" }
    }

    /// 之前驗證過的那台 Mac。
    private var savedPeripheral: UUID? {
        savedPeripheralKey.flatMap { UserDefaults.standard.string(forKey: $0) }.flatMap(UUID.init)
    }

    /// Mac 說過「已解除配對」：記下來，App 重開也不再一直連。配對本身留著，由使用者決定要不要重新掃描。
    private static func unpairedKey(_ pairing: PairingInfo) -> String {
        "presence.link.unpaired.\(pairing.id.uuidString)"
    }

    func connect() {
        guard let central, central.state == .poweredOn, pairing != nil, problem != .unpairedByMac else { return }
        if lostAt == nil, !verified { lostAt = Date() }
        // 系統冷啟動 App 時會交還仍然連著的 Mac：沿用，但要重新取得特徵並打招呼
        if let peripheral, peripheral.state == .connected {
            if !verified { prepare(peripheral, newConnection: true) }
            return
        }
        if let peripheral, peripheral.state == .connecting {
            // 系統交還的待命連線：畫面要顯示正在連，等太久一樣改用搜尋
            stage = .waiting
            state = .connecting
            if reconnectWatch == nil, !fallbackScan { watchReconnect() }
            return
        }
        // 只有一直連著的 iPhone 沿用記住的 Mac。手錶隔很久才直接連一次，Mac 的藍牙位址早就換了，
        // 連記住的那個會一直等（2026-10-17 實測等了 42 秒），重新搜尋約 3 秒就連上
        if keepConnected, let saved = savedPeripheral, let known = central.retrievePeripherals(withIdentifiers: [saved]).first {
            connect(known)
            return
        }
        search()
    }

    /// 沒有記住的 Mac（第一次配對、手錶）：搜尋，找到哪台就試哪台。
    private func search() {
        // 手上那台已經斷了又不重連：放掉，不然搜尋到的都會被當成「已經有一台」而略過，永遠停在搜尋中
        peripheral = nil
        state = .searching
        central?.scanForPeripherals(withServices: [Self.serviceUUID])
        // 手錶沒有指令在等（只是按了「重新連線」）：沒有人會來停，找一陣子就算了
        if LinkRecovery.shouldGoIdle(keepConnected: keepConnected, waiting: !outbox.isEmpty) {
            scheduleIdleDisconnect(after: LinkRecovery.scanWindow)
        }
        guard keepConnected, searchWatch == nil else { return }
        searchWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.scanWindow))
            guard !Task.isCancelled, let self else { return }
            self.searchWatch = nil
            guard self.state == .searching else { return }
            if self.problem == nil { self.problem = .macNotFound }
            if let forgotten = self.forgotten, let key = self.savedPeripheralKey {
                // 回到平常的做法：掛著待命連線，隔一陣子搜尋一次
                self.forgotten = nil
                UserDefaults.standard.set(forgotten.uuidString, forKey: key)
                self.central?.stopScan()
                self.connect()
            }
        }
    }

    private func connect(_ p: CBPeripheral) {
        // 要連了就不必再搜尋；不停的話連上之後還在空轉
        central?.stopScan()
        fallbackScan = false
        backoffEnds = nil
        // 要晚一點才連的是上一次；斷線的回報被略過時會留下來，下次一般的斷線就變成 60 秒後才連
        nextDelay = 0
        peripheral = p
        p.delegate = self
        stage = .waiting
        state = .connecting
        central?.connect(p)
        watchReconnect()
    }

    /// 斷線後把同一台的待命連線掛回去：Mac 一回到範圍內，系統就自動連上並在背景叫醒 App。
    /// `nextDelay` 有值時由系統晚一點才開始連：App 內的計時器在背景不會跑，靠它的話會永遠連不回來。
    private func reconnect(_ p: CBPeripheral) {
        let delay = nextDelay
        nextDelay = 0
        backoffEnds = delay > 0 ? Date().addingTimeInterval(delay) : nil
        stage = .waiting
        state = .connecting
        guard delay > 0 else {
            central?.connect(p)
            if !fallbackScan { watchReconnect() }
            return
        }
        LinkLog.write("[\(deviceName)] \(Int(delay)) 秒後再連")
        central?.connect(p, options: [CBConnectPeripheralOptionStartDelayKey: Int(delay)])
        if problem == .presenceNotRunning {
            // Presence 一打開就會廣播，搜尋得到，不必等到下一次
            scanForKnownMac(reason: "等 Presence 打開")
        } else if !fallbackScan {
            watchReconnect(after: delay + LinkRecovery.pendingBeforeScan)
        }
    }

    /// 待命連線沒有期限，系統不保證多快連上（2026-11 的紀錄：Mac 就在旁邊，132 次重連有 49 次超過 30 秒）。
    /// 等了一下還沒連上就同時搜尋，搜尋到就照重新配對那樣取消再連。
    private func watchReconnect(after fixed: TimeInterval? = nil) {
        reconnectWatch?.cancel()
        reconnectWatch = nil
        guard keepConnected else { return }
        var wait = emptyScans > 0 ? LinkRecovery.rescanDelay(afterEmptyScans: emptyScans)
            : LinkRecovery.scanDelay(afterRestarts: restarts)
        #if DEBUG
        if let pendingBeforeScanForTest, emptyScans == 0 {
            wait = LinkRecovery.scanDelay(afterRestarts: restarts, base: pendingBeforeScanForTest)
        }
        #endif
        // 只有第一次：搜尋到就會取消重連，之後照 3、7.5、15 秒，不會一直打斷建立中的連線
        if eagerScan, restarts == 0, emptyScans == 0 { wait = LinkRecovery.eagerScanDelay }
        if let fixed { wait = fixed }
        reconnectWatch = Task { [weak self, wait] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.reconnectWatch = nil
            self.scanForKnownMac(reason: "待命連線等了 \(wait) 秒")
        }
    }

    private func scanForKnownMac(reason: String) {
        guard keepConnected, !fallbackScan, let central, central.state == .poweredOn, pairing != nil,
              let peripheral, peripheral.state != .connected else { return }
        reconnectWatch?.cancel()
        reconnectWatch = nil
        fallbackScan = true
        LinkLog.write("[\(deviceName)] \(reason)，同時搜尋 Mac")
        central.scanForPeripherals(withServices: [Self.serviceUUID])
        // Mac 不在附近：搜尋一陣子就停，隔久一點再試，不要整晚搜尋
        reconnectWatch = Task { [weak self] in
            let began = Date()
            try? await Task.sleep(for: .seconds(LinkRecovery.scanWindow))
            if let grace = LinkRecovery.scanGrace(elapsed: Date().timeIntervalSince(began)) {
                try? await Task.sleep(for: .seconds(grace))
            }
            guard !Task.isCancelled, let self else { return }
            self.reconnectWatch = nil
            guard self.fallbackScan else { return }
            self.stopFallbackScan()
            self.skippedBackoff = false
            self.emptyScans += 1
            self.problem = LinkRecovery.problemAfterEmptyScan(self.problem, backingOff: self.backingOff)
            LinkLog.write("[\(self.deviceName)] 搜尋了 \(Int(LinkRecovery.scanWindow)) 秒沒找到 Mac，\(Int(LinkRecovery.rescanDelay(afterEmptyScans: self.emptyScans))) 秒後再試")
            self.watchReconnect()
        }
    }

    private func stopFallbackScan() {
        guard fallbackScan else { return }
        fallbackScan = false
        central?.stopScan()
    }

    // MARK: - 附近有別人的 Presence

    /// 搜尋到的不是記住的那台：可能是別人的，也可能是自己的 Mac 換了識別碼。先等一下自己的，沒出現才試它。
    private func holdCandidate(_ other: CBPeripheral) {
        guard candidate == nil else { return }
        candidate = other
        candidateWait = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.strangerPatience))
            guard !Task.isCancelled, let self, let other = self.candidate else { return }
            self.candidate = nil
            guard let own = self.peripheral, own.state != .connected else { return }
            LinkLog.write("[\(self.deviceName)] 搜尋到另一台 Mac \(other.identifier.uuidString.prefix(8))，試試看；記住的那台繼續等")
            // `emptyScans` 不歸零：自己的還是沒找到，旁邊一直有別人的 Mac 也要越隔越久
            self.stopFallbackScan()
            // 試的這台建立連線也要 2 秒左右，不要馬上又搜尋、把它打斷
            self.restarts += 1
            self.standby = own
            self.connect(other)
        }
    }

    private func dropCandidate() {
        candidateWait?.cancel()
        candidate = nil
    }

    /// 不是自己配對的 Mac：記下來，換下一台。
    /// `knowsUs`：Mac 認得配對、只是時間差太多，那就是自己的，不要越隔越久才試。
    private func rejectStranger(_ p: CBPeripheral, reason: String, knowsUs: Bool = false) {
        LinkLog.write("[\(deviceName)] \(p.identifier.uuidString.prefix(8)) \(reason)，換下一台")
        rejectedPeripherals[p.identifier] = (Date(), knowsUs ? 1 : (rejectedPeripherals[p.identifier]?.times ?? 0) + 1)
        watchRejections()
        prepareWatch?.cancel()
        serviceRetry?.cancel()
        // 先放手再取消：晚到的斷線回報就不會被當成自己的
        peripheral = nil
        central?.cancelPeripheralConnection(p)
        linkLost(willReconnect: keepConnected)
        fallbackScan = false
        if let own = standby {
            // 自己那台的待命連線一直掛著：接回來，同時再搜尋
            standby = nil
            peripheral = own
            stage = .waiting
            state = .connecting
            scanForKnownMac(reason: "回頭找自己的 Mac")
        } else if keepConnected, savedPeripheral != nil {
            connect()
        } else {
            search()
        }
    }

    private func isRejected(_ id: UUID) -> Bool {
        guard let rejection = rejectedPeripherals[id] else { return false }
        return LinkRecovery.isRejected(since: rejection.since, times: rejection.times, now: Date())
    }

    private func forgetRejected() {
        rejectionExpiry?.cancel()
        guard !rejectedPeripherals.isEmpty else { return }
        rejectedPeripherals = [:]
        rescan()
    }

    /// 最早的那筆到期時重新搜尋。過期的留著，記得被退回幾次；使用者打開 App、換配對時才清掉。
    private func watchRejections() {
        rejectionExpiry?.cancel()
        let now = Date()
        let waits = rejectedPeripherals.values
            .filter { LinkRecovery.isRejected(since: $0.since, times: $0.times, now: now) }
            .map { LinkRecovery.rejectionLifetime(times: $0.times) - now.timeIntervalSince($0.since) }
        guard let wait = waits.min() else { return }
        rejectionExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait + 0.1))
            guard !Task.isCancelled, let self else { return }
            self.rescan()
            self.watchRejections()
        }
    }

    /// 同一次搜尋裡，系統對同一台只通知一次：要重新開始搜尋，才會再通知剛剛略過的那台。
    private func rescan() {
        guard let central, central.state == .poweredOn, fallbackScan || state == .searching else { return }
        central.stopScan()
        central.scanForPeripherals(withServices: [Self.serviceUUID])
    }

    // MARK: - 驗證

    /// 每次都重新查詢服務：Mac 上的 Presence 重開後服務會重建，沿用快取的特徵會寫到無效的位置。
    private func prepare(_ p: CBPeripheral, newConnection: Bool) {
        p.delegate = self
        round += 1
        command = nil
        pointerCharacteristic = nil
        inputCharacteristic = nil
        discovering = []
        helloIDs = []
        reassembler = LinkReassembler()
        verifyTimeout?.cancel()
        serviceRetries = 0
        if newConnection {
            // 同一條連線重新查服務時不清：前一輪寫的結果還會回來，要認得出來
            writes.removeAll()
            relinked = false
        }
        queryServices(p)
    }

    private func queryServices(_ p: CBPeripheral) {
        serviceRetry?.cancel()
        stage = .discovering
        p.discoverServices([Self.serviceUUID])
        watchPrepare(p)
    }

    /// 查服務、訂閱、打招呼任何一步卡住都有期限。
    private func watchPrepare(_ p: CBPeripheral) {
        prepareWatch?.cancel()
        prepareWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.prepareTimeout))
            guard !Task.isCancelled, let self, !self.verified, let current = self.peripheral, current.identifier == p.identifier,
                  current.state == .connected else { return }
            LinkLog.write("[\(self.deviceName)] \(Int(LinkRecovery.prepareTimeout)) 秒還沒驗證完（卡在\(self.stage.rawValue)），斷掉重連")
            self.startOver(on: current)
        }
    }

    /// 連上了卻驗證不完：斷掉重連。連續發生就隔久一點，不然 Mac 上的 Presence 卡住時，會每 7 秒連一次、沒完沒了。
    private func startOver(on p: CBPeripheral) {
        // 正在試的別台不算，斷掉後會回頭等自己的
        if standby == nil {
            stuckRounds += 1
            if stuckRounds > 1 { nextDelay = LinkRecovery.emptyServiceDelay(stuckRounds - 1) }
        }
        central?.cancelPeripheralConnection(p)
    }

    /// 連得到 Mac、但 Presence 的服務還沒出現（正在重開、剛睡醒）：先不斷線，隔一下再查。都沒有才斷掉、隔久一點再連。
    /// 期間服務一加回來，系統會通知（`didModifyServices`），馬上就查。
    private func presenceMissing(on p: CBPeripheral, _ what: String) {
        guard keepConnected else {
            // 手錶不佔著 Mac
            LinkLog.write("[\(deviceName)] \(what)，斷掉")
            central?.cancelPeripheralConnection(p)
            return
        }
        guard p.state == .connected else { return }
        prepareWatch?.cancel()
        verifyTimeout?.cancel()
        serviceRetry?.cancel()
        stage = .presence
        guard let delay = LinkRecovery.serviceRetryDelay(afterRetries: serviceRetries) else {
            if standby != nil {
                rejectStranger(p, reason: "沒有 Presence 的服務")
                return
            }
            emptyServiceRounds += 1
            nextDelay = LinkRecovery.emptyServiceDelay(emptyServiceRounds)
            LinkLog.write("[\(deviceName)] 重查 \(serviceRetries) 次還是沒有，Presence 沒有開")
            problem = .presenceNotRunning
            central?.cancelPeripheralConnection(p)
            return
        }
        if serviceRetries == 0 { LinkLog.write("[\(deviceName)] \(what)，連線留著等它") }
        serviceRetries += 1
        serviceRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let current = self.peripheral, current.identifier == p.identifier,
                  current.state == .connected else { return }
            self.queryServices(current)
        }
    }

    private func ourServices(of p: CBPeripheral) -> [CBService] {
        p.services?.filter { $0.uuid == CBUUID(string: LinkIdentifiers.service) } ?? []
    }

    private func statusCharacteristics(of p: CBPeripheral) -> [CBCharacteristic] {
        ourServices(of: p).flatMap { $0.characteristics ?? [] }.filter { $0.uuid == CBUUID(string: LinkIdentifiers.status) }
    }

    /// Mac 上 0.3.1 以前的 Presence 每次睡眠醒來都會多加一份服務（舊的沒移除），回覆只從最新那份送出。
    /// 所以每一份的狀態特徵都訂閱，全部訂好才打招呼；指令與雷射筆寫到最後一份（Mac 收到哪一份都一樣處理）。
    private func didDiscoverCharacteristics(on p: CBPeripheral) {
        let characteristics = ourServices(of: p).flatMap { $0.characteristics ?? [] }
        command = characteristics.last { $0.uuid == CBUUID(string: LinkIdentifiers.command) }
        pointerCharacteristic = characteristics.last { $0.uuid == CBUUID(string: LinkIdentifiers.pointer) }
        inputCharacteristic = characteristics.last { $0.uuid == CBUUID(string: LinkIdentifiers.input) }
        let statuses = statusCharacteristics(of: p)
        guard command != nil, !statuses.isEmpty else {
            command = nil
            pointerCharacteristic = nil
            inputCharacteristic = nil
            presenceMissing(on: p, "Mac 的服務不完整")
            return
        }
        stage = .subscribing
        let waiting = statuses.filter { !$0.isNotifying }
        if waiting.isEmpty {
            sendHello()
        } else {
            waiting.forEach { p.setNotifyValue(true, for: $0) }
        }
    }

    private func writeHello() {
        guard let peripheral, let command, let pairing else { return }
        let request = LinkRequest(.hello(deviceName: deviceName))
        guard let frame = try? RequestFrame.make(request, pairing: pairing) else { return }
        helloIDs.insert(request.id)
        writes.add(request.id, round: round, on: command)
        peripheral.writeValue(frame.encoded, for: command, type: .withResponse)
    }

    /// 打招呼並等 Mac 用同一把金鑰回覆；沒回覆再送一次（通知偶爾會掉），5 秒內都沒有就當作不是自己的 Mac。
    private func sendHello() {
        guard !verified, peripheral != nil, command != nil, pairing != nil else { return }
        stage = .greeting
        writeHello()
        verifyTimeout?.cancel()
        verifyTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.helloRetry))
            guard !Task.isCancelled, let self, !self.verified else { return }
            self.writeHello()
            try? await Task.sleep(for: .seconds(LinkRecovery.helloTimeout - LinkRecovery.helloRetry))
            guard !Task.isCancelled, !self.verified, let p = self.peripheral else { return }
            if self.savedPeripheral == p.identifier {
                // 之前驗證過的就是這台：多半是 Mac 上的 Presence 剛重開，斷線重連就好，不要列入黑名單
                LinkLog.write("[\(self.deviceName)] 已知的 Mac 沒有回應打招呼，重新連線")
                self.startOver(on: p)
                return
            }
            self.rejectStranger(p, reason: "沒有回應打招呼")
        }
    }

    /// 打招呼寫不進去或被退回：已經知道結果了，不要等滿 5 秒。
    /// 錯誤碼沒有加密、誰都能回，所以只用來決定隔多久再試、說明原因，不會刪掉配對。
    private func helloFailed(_ failure: WriteFailure, on p: CBPeripheral) {
        guard !verified else { return }
        guard case .rejected(let reason) = failure else {
            if relinked {
                dropLink(reason: "打招呼送不到 Presence")
            } else {
                relink(reason: "打招呼送不到 Presence")
            }
            return
        }
        verifyTimeout?.cancel()
        let known = savedPeripheral == p.identifier
        if known { helloRejections += 1 }
        switch LinkRecovery.helloRejected(known: known, rejections: helloRejections, reason: reason) {
        case .nextMac:
            // 時間差太多的，Mac 是認得配對的
            if reason == .clockSkew { problem = .clockSkew }
            rejectStranger(p, reason: "不接受打招呼", knowsUs: reason == .clockSkew)
        case .retry:
            LinkLog.write("[\(deviceName)] Mac 不接受打招呼，再試一次")
            verifyTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(LinkRecovery.helloRejectionRetry))
                guard !Task.isCancelled else { return }
                self?.sendHello()
            }
        case .slowDown(let problem):
            self.problem = problem
            // 已經知道這次連不回來了，不要讓按鈕再亮好幾秒
            endRecovering()
            nextDelay = LinkRecovery.rejectedRetryDelay
            outbox.fail(.rejected)
            central?.cancelPeripheralConnection(p)
        }
    }

    private func markVerified() {
        guard !verified, let peripheral, command != nil else { return }
        verified = true
        verifyTimeout?.cancel()
        prepareWatch?.cancel()
        reconnectWatch?.cancel()
        reconnectWatch = nil
        searchWatch?.cancel()
        searchWatch = nil
        stopFallbackScan()
        dropCandidate()
        forgotten = nil
        if let standby {
            // 換了識別碼的自己的 Mac：舊的那個不用再等
            self.standby = nil
            central?.cancelPeripheralConnection(standby)
        }
        restarts = 0
        emptyScans = 0
        helloRejections = 0
        emptyServiceRounds = 0
        stuckRounds = 0
        eagerScan = false
        stage = .verified
        if let lostAt {
            LinkLog.write("[\(deviceName)] 連回來了（斷了 \(String(format: "%.1f", Date().timeIntervalSince(lostAt))) 秒）")
            self.lostAt = nil
        }
        problem = nil
        state = .connected
        endRecovering()
        if let key = savedPeripheralKey { UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: key) }
        let waiting = !outbox.isEmpty
        outbox.linkReady()
        // 手錶沒有指令在等（指令已經逾時，Mac 才連上）：放掉，不要佔著 Mac
        if LinkRecovery.shouldGoIdle(keepConnected: keepConnected, waiting: waiting) { scheduleIdleDisconnect() }
        if inputCharacteristic != nil {
            inputRelay.connected()
            updateInputHold()
            // 斷線時打的字
            pumpInput()
        } else {
            inputLinkLost(willReconnect: false)
        }
    }

    private func scheduleIdleDisconnect(after seconds: TimeInterval = 5) {
        guard !keepConnected else { return }
        idleDisconnect?.cancel()
        idleDisconnect = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            // 還有指令在等就不動，它結束時會再排一次
            guard !Task.isCancelled, let self,
                  LinkRecovery.shouldGoIdle(keepConnected: self.keepConnected, waiting: !self.outbox.isEmpty) else { return }
            self.goIdle()
        }
    }

    /// 手錶用完了：停止搜尋、放掉連線。沒找到 Mac 時也要停，不然會一直搜尋，之後走近 Mac 又自己連上、佔住它。
    private func goIdle() {
        stopWatching()
        central?.stopScan()
        // 馬上算斷線：這時又按了一下的話，不能寫進正要斷的連線
        linkLost(willReconnect: false)
        lostAt = nil
        if state == .searching || state == .connecting || state == .connected { state = .idle }
        guard let peripheral else { return }
        if peripheral.state == .connected {
            letGoAt = Date()
        } else {
            // 還沒連上的，取消後系統不一定會回報
            self.peripheral = nil
        }
        central?.cancelPeripheralConnection(peripheral)
    }

    // MARK: - 斷線與修復

    /// 這一輪驗證作廢：斷線、服務換了、或連著卻不通。呼叫之後 `isReady` 一定是 false。
    /// 要在改 `state` 之前呼叫，畫面才不會先看到「不能用」再看到「正在連回來」。
    private func linkLost(willReconnect: Bool) {
        let wasVerified = verified
        verified = false
        round += 1
        command = nil
        pointerCharacteristic = nil
        inputCharacteristic = nil
        // 晚到的打招呼回覆不能算數：特徵已經放掉了
        helloIDs = []
        reassembler = LinkReassembler()
        verifyTimeout?.cancel()
        prepareWatch?.cancel()
        serviceRetry?.cancel()
        if wasVerified || lostAt == nil { lostAt = Date() }
        if !willReconnect {
            endRecovering()
        } else if wasVerified {
            beginRecovering()
        }
        inputLinkLost(willReconnect: willReconnect)
    }

    private func beginRecovering() {
        isRecovering = true
        recoveryExpiry?.cancel()
        recoveryExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.recoveringTime))
            guard !Task.isCancelled else { return }
            self?.isRecovering = false
        }
    }

    private func endRecovering() {
        recoveryExpiry?.cancel()
        if isRecovering { isRecovering = false }
    }

    /// 連線還在：重新查服務、打招呼（約 0.3～0.4 秒），比斷線重連（約 2 秒）快。
    private func restartHandshake(on p: CBPeripheral) {
        linkLost(willReconnect: true)
        if state == .connected { state = .connecting }
        prepare(p, newConnection: false)
    }

    /// Mac 說它要離開了。
    private func saidGoodbye(_ reason: LinkFarewell) {
        guard let peripheral else { return }
        switch reason {
        case .restarting:
            LinkLog.write("[\(deviceName)] Mac 上的 Presence 要重開")
            linkLost(willReconnect: keepConnected)
            state = .connecting
            serviceRetries = 0
            presenceMissing(on: peripheral, "Presence 正在重開")
        case .unpaired:
            LinkLog.write("[\(deviceName)] Mac 解除了配對，不再重連")
            if let pairing { UserDefaults.standard.set(true, forKey: Self.unpairedKey(pairing)) }
            problem = .unpairedByMac
            outbox.fail(.notPaired)
            disconnectAll()
        }
    }

    // MARK: - 收送

    /// 能送雷射筆的位置：連著、驗證過，而且 Mac 版本夠新。
    public var canStreamPointer: Bool {
        #if DEBUG
        if demo { return true }
        #endif
        return state == .connected && verified && pointerCharacteristic != nil
    }

    /// 送一筆雷射筆位置，不等回覆。藍牙送不過來時直接丟掉這筆：下一筆就是更新的位置。
    /// 回傳有沒有送出去：手指剛好停住時沒有下一筆，呼叫的那邊要記得再送一次。
    @discardableResult
    public func streamPointer(_ update: PointerUpdate) -> Bool {
        #if DEBUG
        if demo { return true }
        #endif
        guard verified, let peripheral, let pointerCharacteristic, let pairing,
              peripheral.canSendWriteWithoutResponse,
              let frame = try? PointerFrame.make(update, pairing: pairing) else { return false }
        peripheral.writeValue(frame, for: pointerCharacteristic, type: .withoutResponse)
        return true
    }

    /// 能送觸控板與鍵盤的事件：連著、驗證過，而且 Mac 版本夠新。
    public var canStreamInput: Bool {
        #if DEBUG
        if demo { return true }
        #endif
        return state == .connected && verified && inputCharacteristic != nil
    }

    /// 兩次寫入最少隔這麼久：比手指更新的速度慢一點，連續的移動才會併成一筆，不會塞滿藍牙的佇列。
    private static let inputInterval: TimeInterval = 0.012

    /// 送觸控板與鍵盤的事件，不等回覆。跟雷射筆不同，這裡的事件不能丟：藍牙忙的時候排隊，順序不變。
    /// 斷線正在重連時只留打字（`inputOnHold`）。回傳 false 表示送不到。
    @discardableResult
    public func streamInput(_ events: [InputEvent]) -> Bool {
        #if DEBUG
        if demo { return true }
        #endif
        guard inputRelay.add(events) else { return false }
        lastInputEvent = Date()
        pumpInput()
        return true
    }

    /// 連線斷了，或要重新打招呼：`willReconnect` 時打的字先留著，不然全部丟掉。
    private func inputLinkLost(willReconnect: Bool) {
        if inputRelay.disconnected(at: Date(), willReconnect: willReconnect) { droppedInput += 1 }
        updateInputHold()
    }

    private func updateInputHold() {
        let holding = inputRelay.isHolding
        guard inputOnHold != holding else { return }
        inputOnHold = holding
        inputHoldExpiry?.cancel()
        inputHoldExpiry = nil
        guard holding else { return }
        LinkLog.write("[\(deviceName)] 觸控板斷線，打的字先留著")
        inputHoldExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(InputRelay.grace + 0.1))
            guard !Task.isCancelled, let self else { return }
            if self.inputRelay.expire(at: Date()) {
                LinkLog.write("[\(self.deviceName)] 斷線太久，丟掉留著的字")
                self.droppedInput += 1
            }
            self.updateInputHold()
        }
    }

    private func pumpInput() {
        guard !inputRelay.isEmpty, inputPump == nil else { return }
        // 斷線時留著的字等 `markVerified` 再送
        guard verified, let peripheral, let inputCharacteristic, let pairing else { return }
        // 系統的佇列滿了：等 `peripheralIsReady` 再送
        guard peripheral.canSendWriteWithoutResponse else { return }
        let wait = Self.inputInterval - Date().timeIntervalSince(lastInputWrite)
        guard wait <= 0 else {
            scheduleInputPump(after: wait)
            return
        }
        let room = min(peripheral.maximumWriteValueLength(for: .withoutResponse), 244) - InputFrame.overhead
        let events = inputRelay.take(maxBytes: room)
        guard !events.isEmpty else { return }
        // 標手指動的時間，不是藍牙送出的時間：一批併了幾筆時，Mac 才算得出真正的速度。
        // Mac 只收比上一筆新的，同一個時間點不能送兩筆
        let sentAt = max(lastInputEvent, lastInputStamp.addingTimeInterval(0.000_001))
        lastInputStamp = sentAt
        lastInputWrite = Date()
        if let frame = try? InputFrame.make(InputPacket(events: events, sentAt: sentAt), pairing: pairing) {
            peripheral.writeValue(frame, for: inputCharacteristic, type: .withoutResponse)
        }
        if !inputRelay.isEmpty { scheduleInputPump(after: Self.inputInterval) }
    }

    private func scheduleInputPump(after delay: TimeInterval) {
        inputPump = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.inputPump = nil
            self?.pumpInput()
        }
    }

    private func received(_ chunk: Data) {
        guard let pairing, let whole = reassembler.add(chunk),
              let status = try? LinkCrypto.open(LinkStatus.self, from: whole, key: pairing.symmetricKey,
                                                context: pairing.id.data) else { return }
        #if DEBUG
        if dropsForTest(status) { return }
        #endif
        if let reason = status.farewellReason {
            // 告別的狀態只有原因，不能蓋掉手上的。沒驗證過的連線不算數：可能是有人重播以前錄到的
            if verified { saidGoodbye(reason) }
            return
        }
        if let reply = status.replyTo, helloIDs.contains(reply) { markVerified() }
        // 在場確認一定要回，即使這則狀態比手上的舊
        if let challenge = status.challenge { confirm(challenge) }
        // 等這則回覆的指令先醒來，再做 `onStatus`（它會讀寫鑰匙圈、更新畫面）
        if let reply = status.replyTo, outbox.received(status, replyTo: reply) { relinked = false }
        // 比目前更舊的主動通知（例如延遲送達）不要蓋掉新的狀態
        if let current = self.status, status.replyTo == nil, status.sentAt < current.sentAt { return }
        self.status = status
        lastUpdate = Date()
        announce(status)
    }

    /// 照收到的順序交給 `onStatus` 與 `onEvent`。隔一個回合才做：剛叫醒的指令排在前面，才會真的先跑。
    private func announce(_ status: LinkStatus) {
        undelivered.append(status)
        guard undelivered.count == 1 else { return }
        Task {
            while !undelivered.isEmpty {
                let next = undelivered.removeFirst()
                onStatus?(next)
                if next.event != nil { onEvent?(next) }
            }
        }
    }

    /// Mac 要解鎖前的在場確認：馬上送回去。App 在背景時，系統會為了這個通知叫醒它。
    private func confirm(_ challenge: Data) {
        Task {
            let rssi = await measureRSSI()
            LinkLog.write("[\(deviceName)] 回應 Mac 的在場確認（訊號 \(rssi.map { "\($0) dBm" } ?? "沒有量到")）")
            if case .failure(let failure) = await send(.confirm(challenge: challenge, rssi: rssi), timeout: 5) {
                LinkLog.write("[\(deviceName)] 在場確認沒有送到：\(failure)")
            }
        }
    }

    /// 量一次 Mac 的訊號。平常幾毫秒就有；最多等 0.25 秒，量不到就算了，不能拖慢在場確認。手錶不量。
    private func measureRSSI() async -> Int? {
        guard keepConnected, let peripheral, peripheral.state == .connected else { return nil }
        let token = UUID()
        return await withCheckedContinuation { continuation in
            rssiWaiters[token] = continuation
            peripheral.readRSSI()
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                rssiWaiters.removeValue(forKey: token)?.resume(returning: nil)
            }
        }
    }

    private func handleDisconnect(_ p: CBPeripheral, error: Error?) {
        if let standby, p.identifier == standby.identifier {
            // 正在試別台時，自己那台的待命連線斷了：再掛回去
            if standby.state == .disconnected, central?.state == .poweredOn { central?.connect(standby) }
            return
        }
        // 已經放手的那台（換下一台、取消配對）晚到的回報
        guard p.identifier == peripheral?.identifier else { return }
        // 取消舊的待命連線後馬上重連同一台：舊的回報比新連線晚到。連線其實還在，當成斷線會卡在「連線中」
        guard p.state != .connected else { return }
        // 搜尋到之後自己取消的待命連線
        if let count = cancelledPending[p.identifier], count > 0, p.state != .connected {
            cancelledPending[p.identifier] = count > 1 ? count - 1 : nil
            #if DEBUG
            LinkLog.write("[\(deviceName)] （自己取消的待命連線回報了）")
            #endif
            return
        }
        let outcome = LinkRecovery.afterDisconnect(poweredOn: central?.state == .poweredOn,
                                                   willReconnect: pairing != nil && keepConnected && problem != .unpairedByMac)
        LinkLog.write("[\(deviceName)] 斷線（\(verified ? "原本連著" : "卡在\(stage.rawValue)")）：\(error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "沒有錯誤")")
        letGoAt = nil
        // 會自己連回來：正在等的指令繼續等到自己的時限，不要一斷就回報「連不上」
        linkLost(willReconnect: outcome != .idle)
        switch outcome {
        case .cleanUp:
            endRecovering()
        case .reconnect:
            if let own = standby {
                // 試的那台斷了，還不知道是不是自己的：回頭等自己的，之後搜尋到還會再試
                standby = nil
                peripheral = own
                nextDelay = 0
                stage = .waiting
                state = .connecting
                watchReconnect()
            } else {
                reconnect(p)
            }
        case .idle:
            // 用完就斷，不是「斷線多久了」
            lostAt = nil
            peripheral = nil
            nextDelay = 0
            stage = .offline
            if pairing != nil, problem != .unpairedByMac, !outbox.isEmpty {
                // 手錶還有指令在等（放手的同時又按了一下、送到一半斷線、Presence 正在重開）：
                // 重新找，等到指令自己的時限，不要一斷就說連不上
                connect()
                return
            }
            outbox.fail(.timeout)
            state = pairing == nil ? .notPaired : .idle
        }
    }

    /// 藍牙關掉、重設或權限被收回時，系統不一定回報斷線：自己收拾，開回來才連得上。
    private func radioLost() {
        stopWatching()
        standby = nil
        letGoAt = nil
        if verified || command != nil { linkLost(willReconnect: keepConnected && pairing != nil) }
        endRecovering()
    }
}

extension LinkCentral: LinkPort {
    func refresh() {
        refresh(eager: false)
    }

    func write(_ request: LinkRequest) -> Bool {
        guard let peripheral, let command, let pairing,
              let frame = try? RequestFrame.make(request, pairing: pairing) else { return false }
        writes.add(request.id, round: round, on: command)
        peripheral.writeValue(frame.encoded, for: command, type: .withResponse)
        return true
    }

    func relink(reason: String) {
        guard let peripheral, peripheral.state == .connected else {
            dropLink(reason: reason)
            return
        }
        LinkLog.write("[\(deviceName)] \(reason)，重新查服務")
        relinked = true
        restartHandshake(on: peripheral)
    }

    func dropLink(reason: String) {
        LinkLog.write("[\(deviceName)] \(reason)，斷線重來")
        linkLost(willReconnect: keepConnected)
        if state == .connected { state = .connecting }
        guard let peripheral else { return }
        letGoAt = Date()
        central?.cancelPeripheralConnection(peripheral)
        // 平常斷線一回報就會重連；萬一沒有回報，時間到就搜尋
        watchReconnect()
    }
}

extension LinkCentral: CBCentralManagerDelegate, CBPeripheralDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let s = central.state
        MainActor.assumeIsolated {
            switch s {
            case .poweredOn:
                if pairing != nil, state == .bluetoothOff || state == .unauthorized || state == .idle { state = .idle }
                // 關著的時間不算「找不到 Mac」，從現在起算
                if !verified { lostAt = nil }
                // 系統交還的搜尋不是這次啟動開的，沒人管它：先停，要不要搜尋由下面的 `connect()` 決定
                if restoredScan {
                    restoredScan = false
                    central.stopScan()
                }
                if keepConnected || !outbox.isEmpty { connect() }
            case .unauthorized:
                radioLost()
                outbox.fail(.unauthorized)
                state = .unauthorized
            default:
                radioLost()
                // 真的關掉才放棄；正在重設的馬上會回來，等著的指令照等
                if let failure = LinkRecovery.failure(for: s) { outbox.fail(failure) }
                if pairing != nil { state = .bluetoothOff }
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        nonisolated(unsafe) let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        let scanning = dict[CBCentralManagerRestoredStateScanServicesKey] != nil
        MainActor.assumeIsolated {
            restoredScan = scanning
            // 可能交還兩台（正在試別台時 App 被結束）：先用記住的；另一台連上時會被取消
            let own = savedPeripheral
            if let restored = peripherals.first(where: { $0.identifier == own }) ?? peripherals.first {
                peripheral = restored
                restored.delegate = self
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            guard !isRejected(peripheral.identifier) else { return }
            guard let current = self.peripheral else {
                // 停止搜尋（手錶放手、取消配對）之後晚到的結果不算
                guard state == .searching else { return }
                connect(peripheral)
                return
            }
            // 待命連線掛著的同時搜尋到了
            guard fallbackScan, current.state != .connected else { return }
            // 正在隔久一點再連：找到代表 Presence 可能開了，提早連一次就好。
            // 有廣播、卻一直查不到服務時，每次都提早的話會變成幾秒連一次
            guard !(backingOff && skippedBackoff) else { return }
            let found = LinkRecovery.discovered(peripheral.identifier, waitingFor: current.identifier, own: savedPeripheral)
            guard found != .waitForOwn else {
                holdCandidate(peripheral)
                return
            }
            // Mac 明明在旁邊，照重新配對那樣取消再連
            dropCandidate()
            stopFallbackScan()
            emptyScans = 0
            LinkLog.write("[\(deviceName)] 搜尋到\(found == .tryOther ? "另一台" : "記住的") Mac（\(RSSI) dBm），重新連線")
            if found == .reconnect { cancelledPending[current.identifier, default: 0] += 1 }
            restarts += 1
            skippedBackoff = backingOff
            central.cancelPeripheralConnection(current)
            if found == .backToOwn, let own = standby {
                // 不試另一台了；自己那台的待命連線也取消重來
                standby = nil
                cancelledPending[own.identifier, default: 0] += 1
                central.cancelPeripheralConnection(own)
            }
            connect(peripheral)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            if let standby, peripheral.identifier == standby.identifier {
                LinkLog.write("[\(deviceName)] 自己的 Mac 回來了，不試另一台")
                let other = self.peripheral
                self.standby = nil
                self.peripheral = peripheral
                if let other { central.cancelPeripheralConnection(other) }
            }
            guard peripheral.identifier == self.peripheral?.identifier else {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            reconnectWatch?.cancel()
            reconnectWatch = nil
            stopFallbackScan()
            dropCandidate()
            backoffEnds = nil
            letGoAt = nil
            cancelledPending[peripheral.identifier] = nil
            // 系統可能交還另一個物件
            self.peripheral = peripheral
            prepare(peripheral, newConnection: true)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleDisconnect(peripheral, error: error) }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { handleDisconnect(peripheral, error: error) }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            // 重複查詢時晚到的那一次，不能動到已經驗證好的
            guard peripheral.identifier == self.peripheral?.identifier, !verified else { return }
            let services = ourServices(of: peripheral)
            guard !services.isEmpty else {
                presenceMissing(on: peripheral, "Mac 上沒有 Presence 的服務")
                return
            }
            // 查到了才開始算訂閱與打招呼的時限
            watchPrepare(peripheral)
            if services.count > 1 {
                LinkLog.write("[\(deviceName)] Mac 上有 \(services.count) 份服務（舊版 Presence 睡眠醒來會多加），每一份都訂閱")
            }
            discovering = Set(services.map(ObjectIdentifier.init))
            for service in services {
                peripheral.discoverCharacteristics([CBUUID(string: LinkIdentifiers.command), CBUUID(string: LinkIdentifiers.status),
                                                    CBUUID(string: LinkIdentifiers.pointer), CBUUID(string: LinkIdentifiers.input)],
                                                   for: service)
            }
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            // 上一輪查詢晚到的回呼不算
            guard !verified, discovering.remove(ObjectIdentifier(service)) != nil, discovering.isEmpty else { return }
            didDiscoverCharacteristics(on: peripheral)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let ok = error == nil && characteristic.isNotifying
        MainActor.assumeIsolated {
            guard ok else {
                LinkLog.write("[\(deviceName)] 訂閱 Mac 的狀態失敗：\(error.map { "\($0)" } ?? "沒有開啟")")
                // 服務重建時，舊的那份也會回報「沒有開啟」：只看現在這一輪正在訂閱的
                guard peripheral.identifier == self.peripheral?.identifier, stage == .subscribing,
                      statusCharacteristics(of: peripheral).contains(where: { $0 === characteristic }) else { return }
                // 已經知道不會成功了，不等 `prepareWatch`
                startOver(on: peripheral)
                return
            }
            guard peripheral.identifier == self.peripheral?.identifier, !verified else { return }
            // 每一份都訂好才打招呼，不然回覆可能從還沒訂到的那份送出
            if statusCharacteristics(of: peripheral).allSatisfy(\.isNotifying) { sendHello() }
        }
    }

    /// Mac 上的 Presence 重開時，連線可能還在、服務卻已重建：重新查詢並再打一次招呼。
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let ours = invalidatedServices.contains { $0.uuid == CBUUID(string: LinkIdentifiers.service) }
        MainActor.assumeIsolated {
            guard ours, let current = self.peripheral, peripheral.identifier == current.identifier else { return }
            LinkLog.write("[\(deviceName)] Mac 的服務變了，重新查服務")
            restartHandshake(on: peripheral)
        }
    }

    /// 系統回報 Mac 有沒有收到。拒收（驗證不過、舊版 Mac 收到重送的）不會有回覆：馬上處理，不要等到時限。
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let isCommand = characteristic.uuid == CBUUID(string: LinkIdentifiers.command)
        let failure = WriteFailure(error)
        let detail = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? ""
        MainActor.assumeIsolated {
            guard isCommand, peripheral.identifier == self.peripheral?.identifier,
                  let write = writes.complete(on: characteristic) else { return }
            // 重新查服務之前寫的，結果晚到
            guard write.round == round else { return }
            let isHello = helloIDs.contains(write.request)
            if failure != nil { LinkLog.write("[\(deviceName)] \(isHello ? "打招呼" : "指令")沒有被接受（\(detail)）") }
            if isHello {
                if let failure { helloFailed(failure, on: peripheral) }
            } else {
                outbox.written(write.request, round: write.round, failure: failure)
            }
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        // 127 是系統說「沒有量到」
        let value = error == nil && RSSI.intValue < 20 ? RSSI.intValue : nil
        MainActor.assumeIsolated {
            guard peripheral.identifier == self.peripheral?.identifier else { return }
            let waiting = rssiWaiters
            rssiWaiters = [:]
            waiting.values.forEach { $0.resume(returning: value) }
        }
    }

    public nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated { pumpInput() }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let value = characteristic.value
        MainActor.assumeIsolated {
            // 換掉的那台晚到的片段，不能混進現在這條連線的
            guard peripheral.identifier == self.peripheral?.identifier, let value else { return }
            received(value)
        }
    }
}
