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
        case notPaired, bluetoothUnavailable, timeout, rejected

        public var message: String {
            switch self {
            case .notPaired: String(localized: "還沒有配對 Mac", bundle: .module)
            case .bluetoothUnavailable: String(localized: "藍牙沒有開啟", bundle: .module)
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
    /// 觸控板用到一半斷線、正在自己連回來：這段時間打的字先留著，連回來再送（見 `InputRelay`）。
    public private(set) var inputOnHold = false
    /// 斷線太久、留著的字丟掉了幾次。手機上的文字框要跟著清掉，不然跟 Mac 上的對不起來。
    public private(set) var droppedInput = 0

    /// 收到有事件的狀態（例如 Mac 已鎖定）時呼叫，用來發通知。
    @ObservationIgnored public var onEvent: ((LinkStatus) -> Void)?
    /// 每次收到狀態都呼叫，用來同步給手錶。
    @ObservationIgnored public var onStatus: ((LinkStatus) -> Void)?
    /// 連線狀態改變時呼叫，用來更新小工具。
    @ObservationIgnored public var onStateChange: ((State) -> Void)?

    public var pairing: PairingInfo? {
        didSet {
            guard pairing != oldValue else { return }
            // 換了配對：之前被當成「不是自己的 Mac」的要重新認
            rejectedPeripherals = []
            disconnectAll()
            status = nil
            state = pairing == nil ? .notPaired : .idle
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
    /// 這次連線送過的打招呼（沒回覆會再送一次），回覆對得上任何一個就算驗證過。
    @ObservationIgnored private var helloIDs: Set<UUID> = []
    @ObservationIgnored private var rejectedPeripherals: Set<UUID> = []
    /// 等連線就緒的指令，照開始等的順序：連上後照這個順序叫醒，先按的先送（先「暫停」再「恢復」不能反過來）。
    @ObservationIgnored private var readyWaiters: [(token: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// 時限先到、等待的那一邊還沒登記：記下來，登記時看到就直接放棄，不會留下沒人叫醒的等待，也不會逾時後才送出去。
    @ObservationIgnored private var abandoned: Set<UUID> = []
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
    @ObservationIgnored private var lostAt: Date?
    /// 寫出去、還沒收到系統確認的指令，照順序。Mac 拒收時（`didWriteValueFor` 帶錯誤）對得出是哪一筆。
    @ObservationIgnored private var commandWrites: [UUID] = []
    @ObservationIgnored private var prepareStage = "還沒連上"
    @ObservationIgnored private var replyWaiters: [UUID: CheckedContinuation<LinkStatus?, Never>] = [:]
    @ObservationIgnored private var reassembler = LinkReassembler()
    @ObservationIgnored private var verifyTimeout: Task<Void, Never>?
    @ObservationIgnored private var idleDisconnect: Task<Void, Never>?
    #if DEBUG
    /// App Store 截圖用的示範模式：不連藍牙，指令直接改示範狀態。
    @ObservationIgnored private var demo = false
    #endif

    public init(deviceName: String, keepConnected: Bool, restoreIdentifier: String? = nil) {
        self.deviceName = deviceName
        self.keepConnected = keepConnected
        self.restoreIdentifier = restoreIdentifier
        super.init()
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

    /// 送出指令並等 Mac 回覆最新狀態。
    public func send(_ command: LinkCommand, timeout: TimeInterval = 10) async -> Result<LinkStatus, Failure> {
        guard pairing != nil else { return .failure(.notPaired) }
        #if DEBUG
        if demo { return .success(demoReply(to: command)) }
        #endif
        start()
        idleDisconnect?.cancel()
        let request = LinkRequest(command)
        let started = Date()
        let deadline = started.addingTimeInterval(timeout)
        var reply: LinkStatus?
        var attempts = 0
        // 等連線、送出、等回覆。送出後連線斷了又會自己連回來的話，在時限內用同一個編號再送：
        // Mac 同一個編號只收一次，上一次其實有收到也不會做兩遍（例如翻兩頁）。
        repeat {
            attempts += 1
            if !isReady {
                refresh()
                let token = UUID()
                let ready = await withTimeout(deadline.timeIntervalSinceNow, { await self.waitUntilReady(token) },
                                              onTimeout: { self.abandonReady(token) })
                abandoned.remove(token)
                guard ready == true else {
                    LinkLog.write("[\(deviceName)] 等不到連線就緒（藍牙 \(central?.state.rawValue ?? -1)，\(state)，\(prepareStage)）")
                    scheduleIdleDisconnect()
                    return .failure(central?.state == .poweredOn ? .timeout : .bluetoothUnavailable)
                }
            }
            // 時限剛好用完才連上：不要送了，送出去 Mac 會照做，這邊卻已經回報失敗
            guard deadline.timeIntervalSinceNow > 0.3 else { break }
            reply = await withTimeout(deadline.timeIntervalSinceNow, { await self.write(request) },
                                      onTimeout: {
                                          if let waiter = self.replyWaiters.removeValue(forKey: request.id) {
                                              waiter.resume(returning: nil)
                                          } else {
                                              self.abandoned.insert(request.id)
                                          }
                                      }) ?? nil
            abandoned.remove(request.id)
        } while reply == nil && !isReady && state == .connecting && attempts < 3 && deadline.timeIntervalSinceNow > 0.5
        scheduleIdleDisconnect()
        guard let reply else {
            LinkLog.write("[\(deviceName)] 指令 \(command) 沒有回覆（送了 \(attempts) 次）")
            return .failure(central?.state == .poweredOn ? .timeout : .bluetoothUnavailable)
        }
        LinkLog.write("[\(deviceName)] 指令 \(command) 完成（\(Int(Date().timeIntervalSince(started) * 1000)) ms\(attempts > 1 ? "，送了 \(attempts) 次" : "")）")
        return .success(reply)
    }

    private var isReady: Bool { state == .connected && verified }

    #if DEBUG
    /// 測試用：待命連線等多久就改用搜尋（正式是 `LinkRecovery.pendingBeforeScan`）。設很短可以逼出搜尋那條路。
    @ObservationIgnored public var pendingBeforeScanForTest: TimeInterval?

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
        guard pairing != nil, !isReady else { return }
        if eager { eagerScan = true }
        guard let central, central.state == .poweredOn else { return }
        if let peripheral, peripheral.state == .connected { return } // 正在驗證，`prepareWatch` 看著
        if peripheral != nil, state == .connecting {
            // 待命連線才剛掛上去的話先讓它連（`reconnectWatch` 會接手）；已經等過頭又沒在搜尋才補搜尋。
            // 搜尋落空過、正在等下一次的話不等了：使用者現在就要用
            if reconnectWatch == nil || emptyScans > 0 || (eagerScan && restarts == 0) { scanForKnownMac(reason: "還沒連上") }
        } else {
            connect()
        }
    }

    public func disconnectAll() {
        verifyTimeout?.cancel()
        idleDisconnect?.cancel()
        reconnectWatch?.cancel()
        prepareWatch?.cancel()
        fallbackScan = false
        restarts = 0
        emptyScans = 0
        eagerScan = false
        cancelledPending = [:]
        lostAt = nil
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.stopScan()
        peripheral = nil
        command = nil
        verified = false
        inputLinkLost(willReconnect: false)
        failWaiters()
        if pairing != nil { state = .idle }
    }

    // MARK: - 連線

    private var savedPeripheralKey: String? {
        pairing.map { "presence.link.peripheral.\($0.id.uuidString)" }
    }

    func connect() {
        guard let central, central.state == .poweredOn, pairing != nil else { return }
        // 系統冷啟動 App 時會交還仍然連著的 Mac：沿用，但要重新取得特徵並打招呼
        if let peripheral, peripheral.state == .connected {
            if !verified { prepare(peripheral) }
            return
        }
        if let peripheral, peripheral.state == .connecting {
            // 系統交還的待命連線：畫面要顯示正在連，等太久一樣改用搜尋
            state = .connecting
            if reconnectWatch == nil, !fallbackScan { watchReconnect() }
            return
        }
        // 只有一直連著的 iPhone 沿用記住的 Mac。手錶隔很久才直接連一次，Mac 的藍牙位址早就換了，
        // 連記住的那個會一直等（2026-10-17 實測等了 42 秒），重新搜尋約 3 秒就連上
        if keepConnected, let key = savedPeripheralKey, let saved = UserDefaults.standard.string(forKey: key).flatMap(UUID.init),
           let known = central.retrievePeripherals(withIdentifiers: [saved]).first {
            connect(known)
            return
        }
        // 手上那台已經斷了又不重連：放掉，不然搜尋到的都會被當成「已經有一台」而略過，永遠停在搜尋中
        peripheral = nil
        state = .searching
        central.scanForPeripherals(withServices: [CBUUID(string: LinkIdentifiers.service)])
    }

    private func connect(_ p: CBPeripheral) {
        // 要連了就不必再搜尋；不停的話連上之後還在空轉
        central?.stopScan()
        fallbackScan = false
        peripheral = p
        p.delegate = self
        state = .connecting
        prepareStage = "等藍牙連上"
        central?.connect(p)
        watchReconnect()
    }

    /// 待命連線沒有期限，系統不保證多快連上（2026-11 的紀錄：Mac 就在旁邊，132 次重連有 49 次超過 30 秒）。
    /// 等了一下還沒連上就同時搜尋，搜尋到就照重新配對那樣取消再連。
    private func watchReconnect() {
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
        reconnectWatch = Task { [weak self] in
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
        central.scanForPeripherals(withServices: [CBUUID(string: LinkIdentifiers.service)])
        // Mac 不在附近：搜尋一陣子就停，隔久一點再試，不要整晚搜尋
        reconnectWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.scanWindow))
            guard !Task.isCancelled, let self else { return }
            self.reconnectWatch = nil
            guard self.fallbackScan else { return }
            self.stopFallbackScan()
            self.emptyScans += 1
            LinkLog.write("[\(self.deviceName)] 搜尋了 \(Int(LinkRecovery.scanWindow)) 秒沒找到 Mac，\(Int(LinkRecovery.rescanDelay(afterEmptyScans: self.emptyScans))) 秒後再試")
            self.watchReconnect()
        }
    }

    private func stopFallbackScan() {
        guard fallbackScan else { return }
        fallbackScan = false
        central?.stopScan()
    }

    /// 每次都重新查詢服務：Mac 上的 Presence 重開後服務會重建，沿用快取的特徵會寫到無效的位置。
    private func prepare(_ p: CBPeripheral) {
        p.delegate = self
        command = nil
        pointerCharacteristic = nil
        inputCharacteristic = nil
        discovering = []
        helloIDs = []
        commandWrites = []
        reassembler = LinkReassembler()
        prepareStage = "查服務"
        p.discoverServices([CBUUID(string: LinkIdentifiers.service)])
        prepareWatch?.cancel()
        prepareWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.prepareTimeout))
            guard !Task.isCancelled, let self, !self.verified, let current = self.peripheral, current.identifier == p.identifier,
                  current.state == .connected else { return }
            LinkLog.write("[\(self.deviceName)] 連上 \(Int(LinkRecovery.prepareTimeout)) 秒還沒驗證完（卡在\(self.prepareStage)），斷掉重連")
            self.central?.cancelPeripheralConnection(current)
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
            // Mac 上的 Presence 正在重開，服務還沒建好：斷掉，等它廣播了再連
            LinkLog.write("[\(deviceName)] Mac 的服務不完整，斷掉重連")
            central?.cancelPeripheralConnection(p)
            return
        }
        prepareStage = "訂閱狀態"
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
        commandWrites.append(request.id)
        peripheral.writeValue(frame.encoded, for: command, type: .withResponse)
    }

    /// 打招呼並等 Mac 用同一把金鑰回覆；沒回覆再送一次（通知偶爾會掉），5 秒內都沒有就當作不是自己的 Mac。
    private func sendHello() {
        guard !verified, peripheral != nil, command != nil, pairing != nil else { return }
        prepareStage = "打招呼"
        writeHello()
        verifyTimeout?.cancel()
        verifyTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LinkRecovery.helloRetry))
            guard !Task.isCancelled, let self, !self.verified else { return }
            self.writeHello()
            try? await Task.sleep(for: .seconds(LinkRecovery.helloTimeout - LinkRecovery.helloRetry))
            guard !Task.isCancelled, !self.verified, let p = self.peripheral else { return }
            if let key = self.savedPeripheralKey, UserDefaults.standard.string(forKey: key) == p.identifier.uuidString {
                // 之前驗證過的就是這台：多半是 Mac 上的 Presence 剛重開，斷線重連就好，不要列入黑名單
                LinkLog.write("[\(self.deviceName)] 已知的 Mac 沒有回應打招呼，重新連線")
                self.central?.cancelPeripheralConnection(p)
                return
            }
            // 不是自己配對的 Mac：記下來，換下一台
            LinkLog.write("[\(self.deviceName)] \(p.identifier.uuidString.prefix(8)) 沒有回應打招呼，換下一台")
            self.rejectedPeripherals.insert(p.identifier)
            self.prepareWatch?.cancel()
            self.central?.cancelPeripheralConnection(p)
            self.peripheral = nil
            self.fallbackScan = false
            self.state = .searching
            self.central?.scanForPeripherals(withServices: [CBUUID(string: LinkIdentifiers.service)])
        }
    }

    private func markVerified() {
        guard !verified, let peripheral else { return }
        verified = true
        verifyTimeout?.cancel()
        prepareWatch?.cancel()
        reconnectWatch?.cancel()
        reconnectWatch = nil
        stopFallbackScan()
        restarts = 0
        emptyScans = 0
        eagerScan = false
        prepareStage = "已驗證"
        if let lostAt {
            LinkLog.write("[\(deviceName)] 連回來了（斷了 \(String(format: "%.1f", Date().timeIntervalSince(lostAt))) 秒）")
            self.lostAt = nil
        }
        state = .connected
        if let key = savedPeripheralKey { UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: key) }
        let waiters = readyWaiters
        readyWaiters = []
        waiters.forEach { $0.continuation.resume(returning: true) }
        if inputCharacteristic != nil {
            inputRelay.connected()
            updateInputHold()
            // 斷線時打的字
            pumpInput()
        } else {
            inputLinkLost(willReconnect: false)
        }
    }

    private func scheduleIdleDisconnect() {
        guard !keepConnected else { return }
        idleDisconnect?.cancel()
        idleDisconnect = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, let p = self.peripheral else { return }
            self.central?.cancelPeripheralConnection(p)
        }
    }

    // MARK: - 收送

    private func waitUntilReady(_ token: UUID) async -> Bool {
        if isReady { return true }
        if abandoned.remove(token) != nil { return false }
        return await withCheckedContinuation { readyWaiters.append((token, $0)) }
    }

    private func abandonReady(_ token: UUID) {
        if let index = readyWaiters.firstIndex(where: { $0.token == token }) {
            readyWaiters.remove(at: index).continuation.resume(returning: false)
        } else {
            abandoned.insert(token)
        }
    }

    private func write(_ request: LinkRequest) async -> LinkStatus? {
        guard abandoned.remove(request.id) == nil, let peripheral, let command, let pairing,
              let frame = try? RequestFrame.make(request, pairing: pairing) else { return nil }
        return await withCheckedContinuation { continuation in
            replyWaiters[request.id] = continuation
            commandWrites.append(request.id)
            peripheral.writeValue(frame.encoded, for: command, type: .withResponse)
        }
    }

    /// 能送雷射筆的位置：連著、驗證過，而且 Mac 版本夠新。
    public var canStreamPointer: Bool {
        #if DEBUG
        if demo { return true }
        #endif
        return state == .connected && verified && pointerCharacteristic != nil
    }

    /// 送一筆雷射筆位置，不等回覆。藍牙送不過來時直接丟掉這筆：下一筆就是更新的位置。
    public func streamPointer(_ update: PointerUpdate) {
        #if DEBUG
        if demo { return }
        #endif
        guard verified, let peripheral, let pointerCharacteristic, let pairing,
              peripheral.canSendWriteWithoutResponse,
              let frame = try? PointerFrame.make(update, pairing: pairing) else { return }
        peripheral.writeValue(frame, for: pointerCharacteristic, type: .withoutResponse)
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
        if let reply = status.replyTo, helloIDs.contains(reply) { markVerified() }
        // 在場確認一定要回，即使這則狀態比手上的舊
        if let challenge = status.challenge { confirm(challenge) }
        // 比目前更舊的主動通知（例如延遲送達）不要蓋掉新的狀態
        if let current = self.status, status.replyTo == nil, status.sentAt < current.sentAt { return }
        self.status = status
        lastUpdate = Date()
        onStatus?(status)
        if status.event != nil { onEvent?(status) }
        if let reply = status.replyTo, let waiter = replyWaiters.removeValue(forKey: reply) {
            waiter.resume(returning: status)
        }
    }

    /// Mac 要解鎖前的在場確認：馬上送回去。App 在背景時，系統會為了這個通知叫醒它。
    private func confirm(_ challenge: Data) {
        LinkLog.write("[\(deviceName)] 回應 Mac 的在場確認")
        Task {
            if case .failure(let failure) = await send(.confirm(challenge: challenge), timeout: 5) {
                LinkLog.write("[\(deviceName)] 在場確認沒有送到：\(failure)")
            }
        }
    }

    /// 送出去的指令等不到回覆了。`ready` 是連等連線的也一起放棄（不會自己連回來的時候）。
    private func failWaiters(ready: Bool = true) {
        if ready {
            let waiting = readyWaiters
            readyWaiters = []
            waiting.forEach { $0.continuation.resume(returning: false) }
        }
        let replies = replyWaiters
        replyWaiters = [:]
        replies.values.forEach { $0.resume(returning: nil) }
    }

    /// 時限到了只放棄自己在等的（`onTimeout`），不能連別的指令在等的一起放棄。
    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ operation: @escaping @MainActor () async -> T,
                                          onTimeout: @escaping @MainActor () -> Void) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(seconds, 0)))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil { onTimeout() }
            return first
        }
    }

    private func handleDisconnect(_ p: CBPeripheral, error: Error?) {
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
        let wasVerified = verified
        command = nil
        pointerCharacteristic = nil
        inputCharacteristic = nil
        verified = false
        verifyTimeout?.cancel()
        prepareWatch?.cancel()
        reassembler = LinkReassembler()
        let willReconnect = pairing != nil && keepConnected && !rejectedPeripherals.contains(p.identifier)
        // 會自己連回來：正在等連線的指令繼續等到自己的時限，不要一斷就回報「連不上」
        failWaiters(ready: !willReconnect)
        inputLinkLost(willReconnect: willReconnect)
        if wasVerified || lostAt == nil { lostAt = Date() }
        LinkLog.write("[\(deviceName)] 斷線（\(wasVerified ? "原本連著" : "卡在\(prepareStage)")）：\(error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "沒有錯誤")")
        guard pairing != nil else { return }
        if willReconnect {
            // 登記待命連線：Mac 一回到範圍內，系統就自動連上並在背景叫醒 App
            state = .connecting
            prepareStage = "等藍牙連上"
            central?.connect(p)
            if !fallbackScan { watchReconnect() }
        } else {
            state = .idle
            peripheral = nil
        }
    }
}

extension LinkCentral: CBCentralManagerDelegate, CBPeripheralDelegate {
    public nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let s = central.state
        MainActor.assumeIsolated {
            switch s {
            case .poweredOn:
                if pairing != nil, state == .bluetoothOff || state == .unauthorized || state == .idle { state = .idle }
                // 系統交還的搜尋不是這次啟動開的，沒人管它：先停，要不要搜尋由下面的 `connect()` 決定
                if restoredScan {
                    restoredScan = false
                    central.stopScan()
                }
                if keepConnected || !readyWaiters.isEmpty { connect() }
            case .unauthorized: state = .unauthorized
            default:
                // 藍牙關掉時系統不一定回報斷線：自己收拾，開回來才連得上
                reconnectWatch?.cancel()
                reconnectWatch = nil
                prepareWatch?.cancel()
                verifyTimeout?.cancel()
                fallbackScan = false
                cancelledPending = [:]
                if verified || command != nil {
                    verified = false
                    command = nil
                    pointerCharacteristic = nil
                    inputCharacteristic = nil
                    failWaiters(ready: false)
                    inputLinkLost(willReconnect: keepConnected && pairing != nil)
                }
                if pairing != nil { state = .bluetoothOff }
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        nonisolated(unsafe) let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        let scanning = dict[CBCentralManagerRestoredStateScanServicesKey] != nil
        MainActor.assumeIsolated {
            restoredScan = scanning
            if let restored {
                peripheral = restored
                restored.delegate = self
            }
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any], rssi RSSI: NSNumber) {
        MainActor.assumeIsolated {
            guard !rejectedPeripherals.contains(peripheral.identifier) else { return }
            if let current = self.peripheral {
                // 待命連線掛著的同時搜尋到了：Mac 明明在旁邊，照重新配對那樣取消再連
                guard fallbackScan, current.state != .connected else { return }
                stopFallbackScan()
                emptyScans = 0
                let same = current.identifier == peripheral.identifier
                LinkLog.write("[\(deviceName)] 搜尋到\(same ? "記住的" : "另一台") Mac（\(RSSI) dBm），重新連線")
                if same { cancelledPending[current.identifier, default: 0] += 1 }
                restarts += 1
                central.cancelPeripheralConnection(current)
                connect(peripheral)
                return
            }
            central.stopScan()
            connect(peripheral)
        }
    }

    public nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard peripheral.identifier == self.peripheral?.identifier else {
                central.cancelPeripheralConnection(peripheral)
                return
            }
            reconnectWatch?.cancel()
            reconnectWatch = nil
            stopFallbackScan()
            cancelledPending[peripheral.identifier] = nil
            // 系統可能交還另一個物件
            self.peripheral = peripheral
            prepare(peripheral)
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
            let services = ourServices(of: peripheral)
            guard !services.isEmpty else {
                central?.cancelPeripheralConnection(peripheral)
                return
            }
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
            guard discovering.remove(ObjectIdentifier(service)) != nil, discovering.isEmpty else { return }
            didDiscoverCharacteristics(on: peripheral)
        }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let ok = error == nil && characteristic.isNotifying
        MainActor.assumeIsolated {
            guard ok else {
                // 留給 `prepareWatch` 斷掉重連
                LinkLog.write("[\(deviceName)] 訂閱 Mac 的狀態失敗：\(error.map { "\($0)" } ?? "沒有開啟")")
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
            guard ours, peripheral == self.peripheral else { return }
            LinkLog.write("[\(deviceName)] Mac 的服務變了，重新連線")
            verified = false
            verifyTimeout?.cancel()
            if state == .connected { state = .connecting }
            failWaiters(ready: false)
            inputLinkLost(willReconnect: true)
            prepare(peripheral)
        }
    }

    /// Mac 拒收指令（驗證不過、舊版 Mac 收到重送的）不會有回覆：馬上結束等待，不要等到時限。
    public nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let isCommand = characteristic.uuid == CBUUID(string: LinkIdentifiers.command)
        let failed = error != nil
        MainActor.assumeIsolated {
            guard isCommand, peripheral.identifier == self.peripheral?.identifier, !commandWrites.isEmpty else { return }
            let id = commandWrites.removeFirst()
            guard failed else { return }
            LinkLog.write("[\(deviceName)] Mac 拒收指令\(helloIDs.contains(id) ? "（打招呼）" : "")")
            replyWaiters.removeValue(forKey: id)?.resume(returning: nil)
        }
    }

    public nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated { pumpInput() }
    }

    public nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let value = characteristic.value
        MainActor.assumeIsolated { if let value { received(value) } }
    }
}
