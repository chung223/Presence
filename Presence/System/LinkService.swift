@preconcurrency import CoreBluetooth // 回呼都在主執行緒（queue: nil）
import Foundation
import Observation
import os
import PresenceCore
import PresenceLink
import Security

/// 已配對的 iPhone 或 Apple Watch。手錶沿用 iPhone 的配對，所以一個配對可能有兩種裝置名稱。
struct PairedDevice: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String?
    let createdAt: Date
    var lastSeen: Date?
}

/// 配對清單存在 UserDefaults；每個配對的金鑰存在鑰匙圈。
struct PairedDeviceStore {
    private static let listKey = "link.devices"
    private static let keychainService = "com.chung.presence.link"

    static func load() -> [PairedDevice] {
        guard let data = UserDefaults.standard.data(forKey: listKey),
              let devices = try? JSONDecoder().decode([PairedDevice].self, from: data) else { return [] }
        return devices
    }

    static func save(_ devices: [PairedDevice]) {
        if Demo.isActive { return }
        if let data = try? JSONEncoder().encode(devices) { UserDefaults.standard.set(data, forKey: listKey) }
    }

    static func key(for id: UUID) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func storeKey(_ key: Data, for id: UUID) {
        if Demo.isActive { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = key
        item[kSecAttrLabel as String] = "Presence 配對金鑰"
        SecItemAdd(item as CFDictionary, nil)
    }

    static func removeKey(for id: UUID) {
        if Demo.isActive { return }
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: id.uuidString,
        ] as CFDictionary)
    }
}

/// 讓 iPhone 與 Apple Watch 的 Presence Remote 連進來（Mac 當藍牙週邊）。
///
/// - 指令都經過加密與驗證，並擋掉重送；不認得的配對一律不理。
/// - 每條連線在第一筆有效指令後才綁定配對，之後用該配對的金鑰加密狀態通知。
/// - 只有在有配對（或正在配對）時才廣播，平常不讓旁人看到這台 Mac 在跑 Presence。
@Observable
final class LinkService: NSObject {
    private(set) var devices: [PairedDevice] = PairedDeviceStore.load()
    /// 目前連著的配對（配對編號 → 裝置名稱）。
    private(set) var connected: [UUID: String] = [:]
    /// 正在顯示 QR code、等待 iPhone 掃描的配對。
    private(set) var pendingPairing: PairingInfo?
    /// 等待中的配對剛剛完成。
    private(set) var pairingCompleted = false

    /// 收到鎖定、暫停、簡報等指令；做不成時回傳原因，跟著回覆送回 iPhone 或手錶。
    @ObservationIgnored var onCommand: ((LinkCommand) -> CommandRefusal?)?
    /// 雷射筆與聚光燈的位置（連續送來，不回覆）。
    @ObservationIgnored var onPointer: ((PointerUpdate) -> Void)?
    /// 觸控板與鍵盤的事件（連續送來，不回覆）。
    @ObservationIgnored var onInput: (([InputEvent], Date) -> Void)?
    /// 正在送觸控板與鍵盤事件的裝置斷線了：拖曳中斷線的話，Mac 上的滑鼠鍵要放開。
    @ObservationIgnored var onInputDisconnected: (() -> Void)?
    /// 已配對的裝置連上並打過招呼。
    @ObservationIgnored var onDeviceConnected: ((String) -> Void)?
    /// 提供目前狀態給通知用；event 由呼叫端帶入。
    @ObservationIgnored var statusProvider: (() -> LinkStatus)?

    private struct Session {
        let central: CBCentral
        var pairingID: UUID?
        var messageID: UInt8 = 0
        var queue: [Data] = []
        /// 打招呼時報的名稱。
        var deviceName: String?
        /// 佇列裡有補送的解鎖通知，全部送出後才能把它清掉。
        var carriesAlert = false

        /// 手錶打招呼時一律報這個名稱（見 PresenceLink 的手錶端）。
        var isWatch: Bool { deviceName == "Apple Watch" }
    }

    @ObservationIgnored private var manager: CBPeripheralManager?
    @ObservationIgnored private var statusCharacteristic: CBMutableCharacteristic?
    @ObservationIgnored private var sessions: [UUID: Session] = [:]
    @ObservationIgnored private var guards: [UUID: ReplayGuard] = [:]
    @ObservationIgnored private var pointerGuards: [UUID: PointerGuard] = [:]
    @ObservationIgnored private var inputGuards: [UUID: PointerGuard] = [:]
    /// 正在送觸控板與鍵盤事件的連線。手錶連上又斷開很平常，不能因此放開 iPhone 正在拖曳的滑鼠鍵。
    @ObservationIgnored private var inputCentral: UUID?
    @ObservationIgnored private var keys: [UUID: Data] = [:]
    @ObservationIgnored private var challenge: PendingChallenge?
    /// 你不在時有人解鎖、但手機當時沒連著的配對：等手機連回來再補說。只留在記憶體。
    @ObservationIgnored private var undeliveredAlerts: [UUID: UndeliveredAlert] = [:]
    /// 正在等系統把服務加好。這時開始廣播的話，手機連得上卻找不到服務。
    @ObservationIgnored private var addingService = false
    @ObservationIgnored private var advertiseRetries = 0
    /// 查斷線時 Mac 這一半的紀錄。不記金鑰、內容，連線只記識別碼前 8 碼。
    @ObservationIgnored private let logger = Logger(subsystem: "com.chung.presence", category: "link")

    private struct PendingChallenge {
        var challenge: PresenceChallenge
        let lifetime: TimeInterval
        let continuation: CheckedContinuation<PresenceConfirmation, Never>
    }

    enum PresenceConfirmation: Equatable {
        /// rssi 是手機自己量到的 Mac 訊號，只寫進解鎖的經過，不拿來決定要不要解鎖；舊版手機沒有。
        case confirmed(deviceName: String, rssi: Int?)
        /// 時限內沒有任何已配對的裝置連著
        case noDevice
        /// 有裝置連著，但沒有回應（例如 App 版本太舊）
        case noResponse
    }

    private var shouldAdvertise: Bool { !devices.isEmpty || pendingPairing != nil }

    /// 有沒有已配對的裝置正在聽。沒有的話不必每秒準備狀態。
    var hasListeners: Bool { sessions.values.contains { $0.pairingID != nil } }

    /// 有配對、但現在一台都沒連上。
    var isMissingCompanion: Bool { !devices.isEmpty && connected.isEmpty }

    func start() {
        if Demo.isActive { return }
        guard shouldAdvertise else {
            stop()
            return
        }
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: nil)
        } else if manager?.state == .poweredOn, manager?.isAdvertising == false {
            advertise()
        }
    }

    func stop() {
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager = nil
        statusCharacteristic = nil
        addingService = false
        sessions = [:]
        connected = [:]
        if inputCentral != nil { inputDisconnected() }
    }

    /// 結束或重開之前跟連著的裝置說一聲，它們才不會等到逾時才發現。在 `applicationWillTerminate` 呼叫。
    func sayGoodbye() {
        let listening = sessions.filter { $0.value.pairingID != nil }
        guard !listening.isEmpty else { return }
        for (centralID, session) in listening {
            guard let pairingID = session.pairingID, let key = key(for: pairingID) else { continue }
            sendFarewell(.restarting, to: centralID, pairingID: pairingID, key: key)
        }
        // 送出去要一點時間，馬上結束的話系統會直接丟掉
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    /// 告別只帶原因和現在的狀態，其他欄位留空：越短越容易一次送完。
    /// 舊版手機不認得原因，會把整則當成一般狀態顯示，所以名稱、在不在、有沒有鎖要是真的。
    private func sendFarewell(_ reason: LinkFarewell, to centralID: UUID, pairingID: UUID, key: Data) {
        let current = statusProvider?()
        var status = LinkStatus(macName: current?.macName ?? "", presence: current?.presence ?? .waiting,
                                summary: current?.summary ?? "", locked: current?.locked ?? false)
        status.farewell = reason.rawValue
        // 還沒送完的狀態已經沒有用了，不要排在告別前面。第一段可能已經送出，手機會丟掉那則不完整的
        sessions[centralID]?.queue = []
        send(status, to: centralID, pairingID: pairingID, key: key)
    }

    #if DEBUG
    /// 示範模式：不廣播，直接顯示假的已配對裝置。
    func startDemo(devices: [PairedDevice], connected: [UUID: String]) {
        self.devices = devices
        self.connected = connected
    }
    #endif

    // MARK: - 配對

    func beginPairing() -> PairingInfo {
        cancelPairing()
        let pairing = PairingInfo.generate(macName: Demo.isActive ? "MacBook Pro" : Host.current().localizedName ?? "Mac")
        PairedDeviceStore.storeKey(pairing.key, for: pairing.id)
        keys[pairing.id] = pairing.key
        pendingPairing = pairing
        pairingCompleted = false
        start()
        return pairing
    }

    /// 關掉配對畫面時呼叫：還沒有裝置用過的配對就作廢。
    func cancelPairing() {
        guard let pending = pendingPairing else { return }
        pendingPairing = nil
        if !devices.contains(where: { $0.id == pending.id }) {
            PairedDeviceStore.removeKey(for: pending.id)
            keys[pending.id] = nil
        }
        start()
    }

    func remove(_ id: UUID) {
        let key = key(for: id)
        devices.removeAll { $0.id == id }
        PairedDeviceStore.save(devices)
        PairedDeviceStore.removeKey(for: id)
        keys[id] = nil
        guards[id] = nil
        pointerGuards[id] = nil
        inputGuards[id] = nil
        connected[id] = nil
        undeliveredAlerts[id] = nil
        logger.notice("unpaired \(Self.short(id), privacy: .public)")
        for (centralID, session) in sessions where session.pairingID == id {
            sessions[centralID]?.pairingID = nil
            // 正在拖曳的話，它之後的「放開」不會再收：現在就放開，滑鼠鍵才不會一直按著
            if centralID == inputCentral { inputDisconnected() }
            // 跟手機說是這裡解除的：不說的話，它只會一直找不到 Mac，或一直被拒絕
            if let key { sendFarewell(.unpaired, to: centralID, pairingID: id, key: key) }
        }
        // 金鑰已經刪了，它之後送來的一律不收；只有收掉藍牙服務要等告別送出去
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            start()
        }
    }

    // MARK: - 在場確認

    /// 請已配對的裝置用金鑰送回一個隨機挑戰，證明它此刻真的連在這台 Mac 上。
    /// 還沒有裝置連著時一直等到時限，期間連上的也會收到挑戰。
    func confirmPresence(within lifetime: TimeInterval) async -> PresenceConfirmation {
        finishChallenge(with: .noResponse)
        let pending = PresenceChallenge()
        return await withCheckedContinuation { continuation in
            challenge = PendingChallenge(challenge: pending, lifetime: lifetime, continuation: continuation)
            for (centralID, session) in sessions {
                guard let pairingID = session.pairingID, var status = statusProvider?() else { continue }
                status.challenge = pending.nonce
                if challenge?.challenge.markSent(to: centralID) == true {
                    send(status, to: centralID, pairingID: pairingID)
                }
            }
            Task { [weak self] in
                var resent = 0
                while let self, let delay = pending.nextResend(resent: resent, at: Date(),
                                                               finished: self.challenge?.challenge.nonce != pending.nonce) {
                    try? await Task.sleep(for: .seconds(delay))
                    resent += 1
                    if self.challenge?.challenge.nonce == pending.nonce { self.sendChallengeAgain(pending.nonce) }
                }
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(lifetime))
                guard let self, self.challenge?.challenge.nonce == pending.nonce else { return }
                self.finishChallenge(with: self.challenge?.challenge.sentTo.isEmpty == false ? .noResponse : .noDevice)
            }
        }
    }

    /// 同一個挑戰再送一次給每條連線。只認第一個回應，多送不會放寬什麼。
    private func sendChallengeAgain(_ nonce: Data) {
        guard var status = statusProvider?() else { return }
        status.challenge = nonce
        for (centralID, session) in sessions {
            guard let pairingID = session.pairingID else { continue }
            _ = challenge?.challenge.markSent(to: centralID)
            send(status, to: centralID, pairingID: pairingID)
        }
    }

    /// 已經不需要確認了（例如 Apple Watch 先解開了）。
    func cancelPresenceConfirmation() {
        finishChallenge(with: .noResponse)
    }

    private func finishChallenge(with result: PresenceConfirmation) {
        guard let pending = challenge else { return }
        challenge = nil
        pending.continuation.resume(returning: result)
    }

    // MARK: - 通知

    /// 把目前狀態送給所有連著的裝置；event 是要提醒的事件（例如已鎖定）。
    func broadcast(event: LinkEvent? = nil) {
        if event == .unlockedWhileAway { rememberUndelivered() }
        guard hasListeners, let statusProvider else { return }
        var status = statusProvider()
        status.event = event
        for (centralID, session) in sessions {
            guard let pairingID = session.pairingID else { continue }
            send(status, to: centralID, pairingID: pairingID)
        }
    }

    /// 手機現在沒連著的配對，記下這次的通知。只有手錶連著也算沒連：手錶不會跳這種通知。
    private func rememberUndelivered() {
        for device in devices {
            let reachesPhone = sessions.values.contains { $0.pairingID == device.id && $0.deviceName != nil && !$0.isWatch }
            guard !reachesPhone else { continue }
            if undeliveredAlerts[device.id] == nil {
                undeliveredAlerts[device.id] = UndeliveredAlert(at: Date())
            } else {
                undeliveredAlerts[device.id]?.add(at: Date())
            }
        }
    }

    private func send(_ status: LinkStatus, to centralID: UUID, pairingID: UUID, key explicitKey: Data? = nil) {
        guard var session = sessions[centralID], let key = explicitKey ?? key(for: pairingID),
              let sealed = try? LinkCrypto.seal(status, key: .init(data: key), context: pairingID.data) else { return }
        session.messageID &+= 1
        let chunks = LinkChunker.split(sealed, maxChunk: max(20, session.central.maximumUpdateValueLength),
                                       messageID: session.messageID)
        session.queue.append(contentsOf: chunks)
        sessions[centralID] = session
        flush(centralID)
    }

    private func flush(_ centralID: UUID) {
        guard let manager, let characteristic = statusCharacteristic, var session = sessions[centralID] else { return }
        while let next = session.queue.first {
            guard manager.updateValue(next, for: characteristic, onSubscribedCentrals: [session.central]) else { break }
            session.queue.removeFirst()
        }
        if session.queue.isEmpty, session.carriesAlert {
            session.carriesAlert = false
            if let pairingID = session.pairingID { undeliveredAlerts[pairingID] = nil }
        }
        sessions[centralID] = session
    }

    // MARK: - 指令

    private func key(for pairingID: UUID) -> Data? {
        if let key = keys[pairingID] { return key }
        guard devices.contains(where: { $0.id == pairingID }) || pendingPairing?.id == pairingID,
              let key = PairedDeviceStore.key(for: pairingID) else { return nil }
        keys[pairingID] = key
        return key
    }

    /// 回傳不接受的原因；nil 表示收下了。
    private func handle(_ data: Data, from central: CBCentral) -> LinkRejection? {
        guard let frame = RequestFrame(encoded: data) else { return .undecodable }
        guard let key = key(for: frame.pairingID) else { return .unknownPairing }
        let pairing = PairingInfo(id: frame.pairingID, macName: "", key: key)
        guard let request = try? frame.open(with: pairing) else { return .undecodable }
        var replay = guards[frame.pairingID] ?? ReplayGuard()
        guard replay.accept(request, now: Date()) else {
            // 手機斷線重連後重送的（上一次的回覆沒送到）：已經做過了，不再做，只把現在的狀態回給它。
            // 不是重送的，就是兩邊的時間差太多
            guard replay.isDuplicate(request, now: Date()), var status = statusProvider?() else { return .clockSkew }
            if sessions[central.identifier] == nil { sessions[central.identifier] = Session(central: central) }
            sessions[central.identifier]?.pairingID = frame.pairingID
            status.replyTo = request.id
            // 上一次被拒絕的話，這次也要說被拒絕
            status.refusal = replay.refusal(for: request.id)
            send(status, to: central.identifier, pairingID: frame.pairingID)
            return nil
        }
        guards[frame.pairingID] = replay

        // 打招呼是新連線的第一筆：上一條連線沒收到取消訂閱的話（斷線時系統不一定回報），
        // 留著的舊連線物件和沒送完的片段不能沿用，不然回覆送不到，手機等不到就斷線重連
        if case .hello(let deviceName) = request.command {
            // 訊息編號接著用：歸零的話，新回覆的片段會跟手機手上舊回覆的片段湊成一則壞掉的
            sessions[central.identifier] = Session(central: central, messageID: sessions[central.identifier]?.messageID ?? 0,
                                                   deviceName: deviceName)
            // 舊連線上送過的在場確認多半沒到，這次回覆要再帶一次
            challenge?.challenge.forget(central.identifier)
            // 避開 medium 的 100～120 毫秒間隔，並爭取 2 秒的斷線容忍（待實測；系統不一定照辦）
            manager?.setDesiredConnectionLatency(.low, for: central)
            logger.notice("hello from \(Self.short(central.identifier), privacy: .public) (\(deviceName, privacy: .private))")
        }
        if sessions[central.identifier] == nil { sessions[central.identifier] = Session(central: central) }
        sessions[central.identifier]?.pairingID = frame.pairingID

        var refusal: CommandRefusal?
        switch request.command {
        case .hello(let deviceName):
            register(frame.pairingID, name: deviceName)
        case .status:
            touch(frame.pairingID)
        case .lock, .pause, .resume, .presenter, .presentation, .goToSlide, .presentationTimer, .volume:
            touch(frame.pairingID)
            refusal = onCommand?(request.command)
        case .remoteInput(let active):
            touch(frame.pairingID)
            // 打招呼時已經要求過，手指移動最在意，打開觸控板畫面時再要求一次。關掉時不要改成 medium：
            // 同一條連線之後的翻頁和鎖定會變成每 100～120 毫秒才有一次機會
            if active { manager?.setDesiredConnectionLatency(.low, for: central) }
            refusal = onCommand?(request.command)
        case .confirm(let response, let rssi):
            touch(frame.pairingID)
            if let pending = challenge, pending.challenge.accepts(response, at: Date(), within: pending.lifetime) {
                finishChallenge(with: .confirmed(deviceName: connected[frame.pairingID] ?? name(of: frame.pairingID), rssi: rssi))
            }
        }
        if let refusal { guards[frame.pairingID]?.recordRefusal(refusal.rawValue, for: request.id) }
        if var status = statusProvider?() {
            status.replyTo = request.id
            status.refusal = refusal?.rawValue
            // 剛連上、還沒收過正在等的挑戰：一起帶過去
            if challenge?.challenge.markSent(to: central.identifier) == true { status.challenge = challenge?.challenge.nonce }
            if case .hello = request.command { attachAlert(to: &status, central: central.identifier, pairingID: frame.pairingID) }
            send(status, to: central.identifier, pairingID: frame.pairingID)
        }
        if case .hello(let deviceName) = request.command, devices.contains(where: { $0.id == frame.pairingID }) {
            onDeviceConnected?(deviceName)
        }
        return nil
    }

    /// 打招呼的回覆順便帶上沒送到的「你不在時有人解鎖」。用現有的事件，舊版手機也看得懂。
    private func attachAlert(to status: inout LinkStatus, central: UUID, pairingID: UUID) {
        guard let alert = undeliveredAlerts[pairingID], let session = sessions[central] else { return }
        switch alert.disposition(isWatch: session.isWatch, at: Date()) {
        case .hold: break
        case .drop: undeliveredAlerts[pairingID] = nil
        case .deliver:
            status.event = .unlockedWhileAway
            status.eventAt = alert.at
            sessions[central]?.carriesAlert = true
        }
    }

    private static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    /// 雷射筆的一筆位置：要是已配對的裝置、解得開、而且比上一筆新。
    private func handlePointer(_ data: Data) {
        guard let pairingID = PointerFrame.pairingID(of: data), devices.contains(where: { $0.id == pairingID }),
              let key = key(for: pairingID), let update = PointerFrame.open(data, key: .init(data: key)) else { return }
        var guardian = pointerGuards[pairingID] ?? PointerGuard()
        guard guardian.accept(update, now: Date()) else { return }
        pointerGuards[pairingID] = guardian
        onPointer?(update)
    }

    /// 觸控板與鍵盤的一筆事件：要是已配對的裝置、解得開、而且比上一筆新。
    private func handleInput(_ data: Data, from central: CBCentral) {
        guard let pairingID = PointerFrame.pairingID(of: data), devices.contains(where: { $0.id == pairingID }),
              let key = key(for: pairingID), let packet = InputFrame.open(data, key: .init(data: key)) else { return }
        var guardian = inputGuards[pairingID] ?? PointerGuard()
        guard guardian.accept(sentAt: packet.sentAt, now: Date()) else { return }
        inputGuards[pairingID] = guardian
        inputCentral = central.identifier
        onInput?(packet.events, packet.sentAt)
    }

    private func inputDisconnected() {
        inputCentral = nil
        onInputDisconnected?()
    }

    private func register(_ id: UUID, name: String) {
        connected[id] = name
        if let index = devices.firstIndex(where: { $0.id == id }) {
            // 手錶沿用 iPhone 的配對：保留第一次配對的名稱（通常是 iPhone）
            if devices[index].name == nil { devices[index].name = name }
            devices[index].lastSeen = Date()
        } else if pendingPairing?.id == id {
            devices.append(PairedDevice(id: id, name: name, createdAt: Date(), lastSeen: Date()))
            pendingPairing = nil
            pairingCompleted = true
        } else {
            return
        }
        PairedDeviceStore.save(devices)
    }

    private func name(of id: UUID) -> String {
        devices.first { $0.id == id }?.name ?? "iPhone"
    }

    private func touch(_ id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].lastSeen = Date()
        PairedDeviceStore.save(devices)
    }

    private func advertise() {
        guard let manager, manager.state == .poweredOn, shouldAdvertise else { return }
        if statusCharacteristic == nil {
            // Mac 睡眠時藍牙狀態會變成關閉，但系統不會清掉已加入的服務。醒來再加一份前先移除舊的，
            // 否則每醒來一次就多一份：iPhone 訂閱最舊的那份，回覆卻從最新的送出，一直收不到（2026-10-25 實測四個多小時疊了 14 份）
            manager.removeAllServices()
            let command = CBMutableCharacteristic(type: CBUUID(string: LinkIdentifiers.command),
                                                  properties: [.write], value: nil, permissions: [.writeable])
            let status = CBMutableCharacteristic(type: CBUUID(string: LinkIdentifiers.status),
                                                 properties: [.notify], value: nil, permissions: [.readable])
            // 雷射筆的位置：寫入不等回覆，一秒約 60 筆
            let pointer = CBMutableCharacteristic(type: CBUUID(string: LinkIdentifiers.pointer),
                                                  properties: [.writeWithoutResponse], value: nil, permissions: [.writeable])
            // 觸控板與鍵盤：一樣不等回覆，手機排隊送，不會掉
            let input = CBMutableCharacteristic(type: CBUUID(string: LinkIdentifiers.input),
                                                properties: [.writeWithoutResponse], value: nil, permissions: [.writeable])
            statusCharacteristic = status
            addingService = true
            let service = CBMutableService(type: CBUUID(string: LinkIdentifiers.service), primary: true)
            service.characteristics = [command, status, pointer, input]
            manager.add(service)
        } else if !addingService, !manager.isAdvertising {
            manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: LinkIdentifiers.service)]])
        }
    }

    /// 加服務或廣播失敗：隔 1、3、10 秒各再試一次，之後交給 `selfCheck`。沒有這個的話，要等睡眠或重開 Presence 才會好。
    private func retryAdvertising() {
        let delays: [TimeInterval] = [1, 3, 10]
        guard delays.indices.contains(advertiseRetries) else { return }
        let delay = delays[advertiseRetries]
        advertiseRetries += 1
        Task {
            try? await Task.sleep(for: .seconds(delay))
            advertise()
        }
    }

    /// 該廣播卻沒在廣播就補上。隔一陣子呼叫一次，手機才不會因為一次失敗就永遠找不到這台 Mac。
    func selfCheck() {
        guard shouldAdvertise, let manager, manager.state == .poweredOn, !addingService, !manager.isAdvertising else { return }
        logger.notice("not advertising, starting again")
        advertise()
    }
}

extension LinkService: CBPeripheralManagerDelegate {
    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let state = peripheral.state
        MainActor.assumeIsolated {
            logger.notice("bluetooth state \(state.rawValue)")
            if state == .poweredOn {
                advertiseRetries = 0
                advertise()
            } else {
                statusCharacteristic = nil
                addingService = false
                sessions = [:]
                connected = [:]
                inputDisconnected()
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        let failure = error?.localizedDescription
        MainActor.assumeIsolated {
            addingService = false
            guard failure == nil else {
                logger.notice("adding service failed: \(failure ?? "", privacy: .public)")
                // 清掉才會重新加；留著的話之後只會開廣播，手機連上卻找不到服務
                statusCharacteristic = nil
                retryAdvertising()
                return
            }
            logger.notice("service added")
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: LinkIdentifiers.service)]])
        }
    }

    nonisolated func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        let failure = error?.localizedDescription
        let alreadyOn = (error as? CBError)?.code == .alreadyAdvertising
        MainActor.assumeIsolated {
            guard let failure, !alreadyOn else {
                advertiseRetries = 0
                logger.notice("advertising")
                return
            }
            logger.notice("advertising failed: \(failure, privacy: .public)")
            retryAdvertising()
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        nonisolated(unsafe) let requests = requests // 回呼本來就在主執行緒
        MainActor.assumeIsolated {
            // 雷射筆的位置、觸控板與鍵盤的事件不等回覆，也不能回覆
            let pointerUUID = CBUUID(string: LinkIdentifiers.pointer)
            let inputUUID = CBUUID(string: LinkIdentifiers.input)
            for request in requests {
                guard let value = request.value else { continue }
                if request.characteristic.uuid == pointerUUID { handlePointer(value) }
                if request.characteristic.uuid == inputUUID { handleInput(value, from: request.central) }
            }
            let requests = requests.filter { $0.characteristic.uuid != pointerUUID && $0.characteristic.uuid != inputUUID }
            var rejection: LinkRejection?
            for request in requests {
                guard let reason = request.value.map({ handle($0, from: request.central) }) ?? .undecodable else { continue }
                logger.notice("rejected \(Self.short(request.central.identifier), privacy: .public): \(String(describing: reason), privacy: .public)")
                rejection = rejection ?? reason
            }
            if let first = requests.first {
                // 不要回 insufficientAuthentication：那是藍牙標準裡「請先配對」的意思，手機可能跳出系統的配對
                peripheral.respond(to: first, withResult: rejection?.attError ?? .success)
            }
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        nonisolated(unsafe) let central = central
        MainActor.assumeIsolated {
            // 重新訂閱就是新連線：換成這次的連線物件，丟掉上一條沒送完的
            let old = sessions[central.identifier]
            sessions[central.identifier] = Session(central: central, pairingID: old?.pairingID, messageID: old?.messageID ?? 0,
                                                   deviceName: old?.deviceName)
            logger.notice("subscribed \(Self.short(central.identifier), privacy: .public)")
            challenge?.challenge.forget(central.identifier)
        }
    }

    nonisolated func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        let id = central.identifier
        MainActor.assumeIsolated {
            logger.notice("unsubscribed \(Self.short(id), privacy: .public)")
            if let pairingID = sessions[id]?.pairingID {
                // 同一個配對還有其他連線（例如手錶）就不移除
                let others = sessions.filter { $0.key != id && $0.value.pairingID == pairingID }
                if others.isEmpty { connected[pairingID] = nil }
            }
            sessions[id] = nil
            if id == inputCentral { inputDisconnected() }
        }
    }

    nonisolated func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        MainActor.assumeIsolated {
            for id in sessions.keys { flush(id) }
        }
    }
}
