import CryptoKit
import Foundation

/// iPhone 當 Mac 的觸控板與鍵盤：手機把操作送到 Mac，Mac 上的 Presence 用輔助使用權限模擬滑鼠和鍵盤。
///
/// iOS 不讓 App 假扮成真正的藍牙鍵盤滑鼠（HID），所以一定要有 Mac 上的 Presence，登入畫面也不能用。
///
/// 跟指令分開，走另一個特徵、寫入不等回覆：翻頁那種一來一回（約 0.1 秒）跟不上手指。
/// 跟雷射筆不同的是這裡的事件不能掉、順序也不能亂（按下、移動、放開），所以手機上要排隊（`InputOutbox`），
/// 不是送不出去就丟掉。打的字也走這條：指令會寫進連線紀錄，打的字不行。
public enum MouseButton: UInt8, Sendable {
    case left = 0, right = 1, middle = 2
}

public enum ScrollPhase: UInt8, Sendable {
    case began = 1, changed = 2
}

/// 沒有字元的鍵。有字元的快捷鍵（例如 ⌘C）用 `InputEvent.shortcut`，Mac 依目前的鍵盤配置找鍵碼。
public enum InputKey: UInt8, Sendable, CaseIterable {
    case returnKey = 1, tab, escape, delete, forwardDelete
    case left, right, up, down
    case home, end, pageUp, pageDown
    case space
}

public struct InputModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let command = InputModifiers(rawValue: 1 << 0)
    public static let option = InputModifiers(rawValue: 1 << 1)
    public static let control = InputModifiers(rawValue: 1 << 2)
    public static let shift = InputModifiers(rawValue: 1 << 3)
}

/// 三指滑動，跟 Mac 觸控板一樣。
public enum SystemGesture: UInt8, Sendable {
    case missionControl = 1, appExpose, previousSpace, nextSpace
}

public enum InputEvent: Equatable, Sendable {
    /// 移動游標，單位是點（已經算過加速）。
    case move(dx: Double, dy: Double)
    /// 捲動，內容跟著手指走（Mac 再依「自然捲動」的設定決定方向）。
    case scroll(dx: Double, dy: Double, phase: ScrollPhase)
    /// 手指離開：Mac 依這個速度（點／秒）繼續滑一段。
    case scrollEnded(vx: Double, vy: Double)
    /// 手指又碰到觸控區：停掉還在滑的慣性。
    case stopScrolling
    case click(MouseButton)
    case button(MouseButton, down: Bool)
    case key(InputKey, InputModifiers)
    case shortcut(String, InputModifiers)
    case text(String)
    case gesture(SystemGesture)
}

extension InputEvent {
    /// 移動與捲動的最大值（16 位元、以 1/8 點為單位）。
    public static let moveLimit = Double(Int16.max) / 8
    /// 每筆事件的開頭：種類、內容長度，各一個位元組。舊版 Mac 靠長度跳過不認得的事件。
    static let headerSize = 2
    static let maxPayload = Int(UInt8.max)

    private enum Tag: UInt8 {
        case move = 1, scroll, scrollEnded, stopScrolling, click, button, key, shortcut, text, gesture
    }

    private static func fixed(_ value: Double) -> Int16 {
        Int16(max(min((value * 8).rounded(), Double(Int16.max)), -Double(Int16.max)))
    }

    private static func whole(_ value: Double) -> Int16 {
        Int16(max(min(value.rounded(), Double(Int16.max)), -Double(Int16.max)))
    }

    private static func bytes(_ values: Int16...) -> Data {
        var data = Data()
        for value in values { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private var parts: (tag: Tag, payload: Data) {
        switch self {
        case .move(let dx, let dy): (.move, Self.bytes(Self.fixed(dx), Self.fixed(dy)))
        case .scroll(let dx, let dy, let phase): (.scroll, Data([phase.rawValue]) + Self.bytes(Self.fixed(dx), Self.fixed(dy)))
        case .scrollEnded(let vx, let vy): (.scrollEnded, Self.bytes(Self.whole(vx), Self.whole(vy)))
        case .stopScrolling: (.stopScrolling, Data())
        case .click(let button): (.click, Data([button.rawValue]))
        case .button(let button, let down): (.button, Data([button.rawValue, down ? 1 : 0]))
        case .key(let key, let modifiers): (.key, Data([key.rawValue, modifiers.rawValue]))
        case .shortcut(let character, let modifiers): (.shortcut, Data([modifiers.rawValue]) + Data(character.utf8))
        case .text(let text): (.text, Data(text.utf8))
        case .gesture(let gesture): (.gesture, Data([gesture.rawValue]))
        }
    }

    var encoded: Data {
        let (tag, payload) = parts
        return Data([tag.rawValue, UInt8(min(payload.count, Self.maxPayload))]) + payload.prefix(Self.maxPayload)
    }

    /// 內容格式不對回傳 nil；不認得的種類也是 nil，由呼叫端跳過。
    fileprivate init?(tag: UInt8, payload: [UInt8]) {
        func int16(_ index: Int) -> Int16 { Int16(bitPattern: UInt16(payload[index]) << 8 | UInt16(payload[index + 1])) }
        switch Tag(rawValue: tag) {
        case .move where payload.count == 4:
            self = .move(dx: Double(int16(0)) / 8, dy: Double(int16(2)) / 8)
        case .scroll where payload.count == 5:
            guard let phase = ScrollPhase(rawValue: payload[0]) else { return nil }
            self = .scroll(dx: Double(int16(1)) / 8, dy: Double(int16(3)) / 8, phase: phase)
        case .scrollEnded where payload.count == 4:
            self = .scrollEnded(vx: Double(int16(0)), vy: Double(int16(2)))
        case .stopScrolling:
            self = .stopScrolling
        case .click where payload.count == 1:
            guard let button = MouseButton(rawValue: payload[0]) else { return nil }
            self = .click(button)
        case .button where payload.count == 2:
            guard let button = MouseButton(rawValue: payload[0]) else { return nil }
            self = .button(button, down: payload[1] != 0)
        case .key where payload.count == 2:
            guard let key = InputKey(rawValue: payload[0]) else { return nil }
            self = .key(key, InputModifiers(rawValue: payload[1]))
        case .shortcut where payload.count >= 2:
            guard let character = String(bytes: payload.dropFirst(), encoding: .utf8) else { return nil }
            self = .shortcut(character, InputModifiers(rawValue: payload[0]))
        case .text:
            guard let text = String(bytes: payload, encoding: .utf8) else { return nil }
            self = .text(text)
        case .gesture where payload.count == 1:
            guard let gesture = SystemGesture(rawValue: payload[0]) else { return nil }
            self = .gesture(gesture)
        default:
            return nil
        }
    }

    /// 把文字切成每段不超過 `maxBytes`，不切斷字元（emoji 的家庭組合算一個字）。
    /// 單一字元就超過上限時才切開它，否則永遠送不出去。
    public static func split(text: String, maxBytes: Int) -> [String] {
        var pieces: [String] = []
        var current = ""
        var size = 0
        func flush() {
            if !current.isEmpty { pieces.append(current) }
            current = ""
            size = 0
        }
        for character in text {
            let length = String(character).utf8.count
            if length > maxBytes {
                flush()
                for scalar in character.unicodeScalars {
                    let scalarSize = String(scalar).utf8.count
                    if size + scalarSize > maxBytes { flush() }
                    current.unicodeScalars.append(scalar)
                    size += scalarSize
                }
                flush()
                continue
            }
            if size + length > maxBytes { flush() }
            current.append(character)
            size += length
        }
        flush()
        return pieces
    }
}

/// 一次寫入的內容：一到多筆事件。
public struct InputPacket: Equatable, Sendable {
    public var events: [InputEvent]
    public var sentAt: Date

    static let version: UInt8 = 1
    static let headerSize = 9

    public init(events: [InputEvent], sentAt: Date = Date()) {
        self.events = events
        self.sentAt = sentAt
    }

    /// 版本、送出時間（8 位元組），接著一筆一筆事件。
    var plain: Data {
        var data = Data([Self.version])
        withUnsafeBytes(of: sentAt.timeIntervalSince1970.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        for event in events { data.append(event.encoded) }
        return data
    }

    init?(plain data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerSize, bytes[0] == Self.version else { return nil }
        let time = bytes[1..<9].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        var events: [InputEvent] = []
        var index = Self.headerSize
        while index + InputEvent.headerSize <= bytes.count {
            let tag = bytes[index]
            let length = Int(bytes[index + 1])
            let start = index + InputEvent.headerSize
            guard start + length <= bytes.count else { break }
            if let event = InputEvent(tag: tag, payload: Array(bytes[start..<start + length])) { events.append(event) }
            index = start + length
        }
        self.init(events: events, sentAt: Date(timeIntervalSince1970: Double(bitPattern: time)))
    }
}

/// 寫給 Mac 的一筆：16 位元組的配對編號，接著是加密的 `InputPacket`。驗證內容多加 "input"，指令和雷射筆的密文都不能拿來用。
public enum InputFrame {
    /// 配對編號 16、AES-GCM 的 nonce 與 tag 共 28、封包開頭 9：一次寫入扣掉這些才是事件能用的空間。
    public static let overhead = 16 + 28 + InputPacket.headerSize

    private static func context(_ pairingID: UUID) -> Data { pairingID.data + Data("input".utf8) }

    public static func make(_ packet: InputPacket, pairing: PairingInfo) throws -> Data {
        guard let sealed = try AES.GCM.seal(packet.plain, using: pairing.symmetricKey,
                                            authenticating: context(pairing.id)).combined else {
            throw LinkCryptoError.malformed
        }
        return pairing.id.data + sealed
    }

    /// 金鑰不對、被改過或格式不對都回傳 nil。
    public static func open(_ data: Data, key: SymmetricKey) -> InputPacket? {
        guard let id = PointerFrame.pairingID(of: data),
              let box = try? AES.GCM.SealedBox(combined: data.dropFirst(16)),
              let plain = try? AES.GCM.open(box, using: key, authenticating: context(id)) else { return nil }
        return InputPacket(plain: plain)
    }
}

/// 手機上等著送出的事件。藍牙忙的時候連續的移動和捲動併成一筆，不會越積越多；點擊、按鍵、文字照順序留著。
public struct InputOutbox: Sendable {
    private var pending: [InputEvent] = []

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }

    func contains(where predicate: (InputEvent) -> Bool) -> Bool { pending.contains(where: predicate) }

    mutating func removeAll(where predicate: (InputEvent) -> Bool) { pending.removeAll(where: predicate) }

    public mutating func add(_ event: InputEvent) {
        if let last = pending.last, let merged = Self.merge(last, event) {
            pending[pending.count - 1] = merged
        } else {
            pending.append(event)
        }
    }

    private static func merge(_ earlier: InputEvent, _ later: InputEvent) -> InputEvent? {
        func fits(_ value: Double) -> Bool { abs(value) <= InputEvent.moveLimit }
        switch (earlier, later) {
        case (.move(let a, let b), .move(let c, let d)):
            return fits(a + c) && fits(b + d) ? .move(dx: a + c, dy: b + d) : nil
        case (.scroll(let a, let b, let phase), .scroll(let c, let d, .changed)):
            return fits(a + c) && fits(b + d) ? .scroll(dx: a + c, dy: b + d, phase: phase) : nil
        default:
            return nil
        }
    }

    /// 取出一次寫入放得下的事件；太長的文字切開，剩下的留到下一次。
    public mutating func take(maxBytes: Int) -> [InputEvent] {
        var taken: [InputEvent] = []
        var used = 0
        while let first = pending.first {
            let room = min(maxBytes - used, InputEvent.maxPayload + InputEvent.headerSize)
            let size = first.encoded.count + (first.payloadWasCut ? 1 : 0)
            if size <= room {
                taken.append(first)
                used += size
                pending.removeFirst()
                continue
            }
            if case .text(let text) = first, room > InputEvent.headerSize,
               let head = InputEvent.split(text: text, maxBytes: room - InputEvent.headerSize).first {
                taken.append(.text(head))
                pending[0] = .text(String(text.unicodeScalars.dropFirst(head.unicodeScalars.count)))
            } else if taken.isEmpty {
                // 一次寫入放不下的非文字事件（不該發生）：丟掉，免得卡住後面所有事件
                pending.removeFirst()
            }
            break
        }
        return taken
    }
}

/// 送觸控板與鍵盤事件的佇列，加上斷線時怎麼辦。
///
/// 藍牙偶爾會斷一兩秒就自己連回來（2026-11-08 實測 1.6–2.1 秒）。這段時間打的字留著，連回來再送，
/// 手機文字框裡的字才跟 Mac 上的一樣；游標移動、點擊和手勢丟掉：連回來時游標不在手指以為的位置。
/// 超過 `grace` 還沒連回來，連字也丟掉。
public struct InputRelay: Sendable {
    /// 斷線後打的字最多留多久。
    public static let grace: TimeInterval = 10

    private enum State: Sendable {
        case offline, live
        case holding(since: Date)
    }

    private var state = State.offline
    private var outbox = InputOutbox()

    public init() {}

    public var isHolding: Bool {
        if case .holding = state { return true }
        return false
    }

    public var isEmpty: Bool { outbox.isEmpty }

    /// 連上而且 Mac 收得到事件：留著的字可以送了。
    public mutating func connected() {
        state = .live
    }

    /// `willReconnect` 是系統會自己連回來。回傳有沒有丟掉打的字。
    @discardableResult
    public mutating func disconnected(at time: Date, willReconnect: Bool) -> Bool {
        switch state {
        case .live where willReconnect:
            outbox.removeAll { !$0.isTyping }
            state = .holding(since: time)
            return false
        case .holding where willReconnect:
            return false
        default:
            return stop()
        }
    }

    /// 連著時全部排隊；斷線等重連時只留打字。回傳 false 表示送不到。
    @discardableResult
    public mutating func add(_ events: [InputEvent]) -> Bool {
        switch state {
        case .offline:
            return false
        case .live:
            for event in events { outbox.add(event) }
        case .holding:
            for event in events where event.isTyping { outbox.add(event) }
        }
        return true
    }

    /// 取出一次寫入放得下的事件；斷線時不取。
    public mutating func take(maxBytes: Int) -> [InputEvent] {
        guard case .live = state else { return [] }
        return outbox.take(maxBytes: maxBytes)
    }

    /// 等太久還沒連回來：丟掉留著的字。回傳有沒有丟掉打的字。
    public mutating func expire(at now: Date) -> Bool {
        guard case .holding(let since) = state, now.timeIntervalSince(since) >= Self.grace else { return false }
        return stop()
    }

    private mutating func stop() -> Bool {
        let lost = outbox.contains { $0.isTyping }
        outbox = InputOutbox()
        state = .offline
        return lost
    }
}

extension InputEvent {
    /// 鍵盤的事件：送到哪裡跟游標在哪裡無關，晚一點送也對。
    var isTyping: Bool {
        switch self {
        case .text, .key, .shortcut: true
        case .move, .scroll, .scrollEnded, .stopScrolling, .click, .button, .gesture: false
        }
    }
}

private extension InputEvent {
    /// 內容超過一個位元組能表示的長度：`encoded` 會截斷，一定要先切開。
    var payloadWasCut: Bool {
        if case .text(let text) = self { return text.utf8.count > InputEvent.maxPayload }
        return false
    }
}

/// Mac 能不能被手機操作。存在 `LinkStatus.remoteInput` 的是字串：新版 Mac 多了狀態，舊版 iPhone 也還解得開整則狀態。
public enum RemoteInputSupport: String, Sendable {
    /// Mac 上沒有允許。
    case disabled
    case enabled
    /// 允許了，但 Presence 沒有輔助使用權限，模擬不了。
    case noAccessibility
}

extension LinkStatus {
    /// nil 表示 Mac 上的 Presence 太舊，或用了這版不認得的狀態。
    public var remoteInputSupport: RemoteInputSupport? {
        remoteInput.flatMap(RemoteInputSupport.init(rawValue:))
    }
}
