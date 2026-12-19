import AppKit
import Carbon
import PresenceCore
import PresenceLink

/// 把手機送來的觸控板與鍵盤事件變成 Mac 上的滑鼠與鍵盤事件（要輔助使用權限，跟自動解鎖輸入密碼相同）。
///
/// 要不要接受這些事件（有沒有允許、螢幕有沒有鎖）由 `AppModel.handleRemoteInput` 判斷，這裡只管怎麼模擬。
final class RemoteInput {
    private let source: CGEventSource? = {
        let source = CGEventSource(stateID: .hidSystemState)
        // 預設送出事件後會暫時擋掉實體滑鼠鍵盤，人同時用 Mac 時會覺得卡住
        source?.localEventsSuppressionInterval = 0
        return source
    }()

    /// 按著的滑鼠鍵（拖曳時移動要用「拖曳」事件）。
    private var held: Set<MouseButton> = []
    /// 送出事件後系統回報的位置會慢一點，連續移動時用自己算的，否則會掉距離。
    private var cursor: (position: CGPoint, at: Date)?
    private var screens: [CGRect] = []
    private var lastClick: (button: MouseButton, at: Date, position: CGPoint, count: Int64)?
    /// 藍牙一批一批來的移動量，分成小步走才順（見 `PointerSmoother`）。
    private var smoother = PointerSmoother()
    private var smoothingTimer: DispatchSourceTimer?
    /// 捲動量只能送整數點，小數留到下一筆。
    private var scrollRemainder = CGPoint.zero
    private var momentumTask: Task<Void, Never>?

    /// 有滑鼠鍵還按著（拖曳到一半）。
    var isHolding: Bool { !held.isEmpty }

    /// 放開所有按著的鍵、停掉慣性。斷線、螢幕鎖定、關掉觸控板畫面時呼叫：不然 Mac 上的滑鼠一直按著。
    func reset() {
        stopMomentum()
        stopSmoothing()
        smoother = PointerSmoother()
        for button in held { press(button, down: false) }
        held = []
        cursor = nil
        lastClick = nil
    }

    /// `sentAt` 是手機標的時間：游標照手機的時間線重播，藍牙的抖動才不會變成游標的抖動。
    func handle(_ events: [InputEvent], sentAt: Date) {
        for event in events {
            // 其他事件之前先走完：點擊不能點在游標還沒到的地方
            if case .move = event {} else { finishMoving() }
            switch event {
            case .move(let dx, let dy):
                stopMomentum()
                smoother.add(dx: dx, dy: dy, sentAt: sentAt.timeIntervalSince1970, at: Date().timeIntervalSince1970)
                startSmoothing()
            case .scroll(let dx, let dy, let phase):
                stopMomentum()
                scroll(dx: dx, dy: dy, phase: phase == .began ? ScrollEvent.began : ScrollEvent.changed)
            case .scrollEnded(let vx, let vy): endScroll(vx: vx, vy: vy)
            case .stopScrolling: stopMomentum()
            case .click(let button):
                stopMomentum()
                press(button, down: true)
                press(button, down: false)
            case .button(let button, let down):
                stopMomentum()
                press(button, down: down)
            case .key(let key, let modifiers): press(key, modifiers: modifiers)
            case .shortcut(let character, let modifiers): press(character: character, modifiers: modifiers)
            case .text(let text): type(text)
            case .gesture(let gesture): perform(gesture)
            }
        }
    }

    // MARK: - 滑鼠

    private var cursorPosition: CGPoint {
        if let cursor, Date().timeIntervalSince(cursor.at) < 0.2 { return cursor.position }
        // 隔了一陣子：人可能用實體滑鼠動過，螢幕也可能換過
        screens = Self.activeScreens()
        return CGEvent(source: nil)?.location ?? .zero
    }

    private static func activeScreens() -> [CGRect] {
        var count: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }

    private func startSmoothing() {
        guard smoothingTimer == nil else { return }
        advanceSmoothing() // 第一步馬上走，手指一動游標就動
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.advanceSmoothing() }
        }
        timer.resume()
        smoothingTimer = timer
    }

    private func advanceSmoothing() {
        if let step = smoother.step(at: Date().timeIntervalSince1970) {
            if step.dx != 0 || step.dy != 0 { move(dx: step.dx, dy: step.dy) }
        } else {
            stopSmoothing()
        }
    }

    private func stopSmoothing() {
        smoothingTimer?.cancel()
        smoothingTimer = nil
    }

    private func finishMoving() {
        stopSmoothing()
        if let rest = smoother.flush() { move(dx: rest.dx, dy: rest.dy) }
    }

    private func move(dx: Double, dy: Double) {
        let from = cursorPosition
        let to = CursorBounds.clamp(CGPoint(x: from.x + dx, y: from.y + dy), to: screens)
        let (type, button): (CGEventType, CGMouseButton) =
            if held.contains(.left) { (.leftMouseDragged, .left) }
            else if held.contains(.right) { (.rightMouseDragged, .right) }
            else if held.contains(.middle) { (.otherMouseDragged, .center) }
            else { (.mouseMoved, .left) }
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: to, mouseButton: button) else { return }
        // 遊戲與 3D 軟體看的是移動量，不是位置
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64((to.x - from.x).rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64((to.y - from.y).rounded()))
        event.post(tap: .cghidEventTap)
        cursor = (to, Date())
    }

    private func press(_ button: MouseButton, down: Bool) {
        let position = cursorPosition
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
        var count = lastClick?.count ?? 1
        if down {
            // 連點：系統靠這個數字分辨單擊、雙擊和三擊，不是靠時間
            let continues = lastClick.map {
                $0.button == button && Date().timeIntervalSince($0.at) < NSEvent.doubleClickInterval
                    && hypot($0.position.x - position.x, $0.position.y - position.y) < 6
            } ?? false
            count = continues ? count + 1 : 1
            lastClick = (button, Date(), position, count)
            held.insert(button)
        } else {
            held.remove(button)
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: down ? downType : upType,
                                  mouseCursorPosition: position, mouseButton: cgButton) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: count)
        event.post(tap: .cghidEventTap)
    }

    // MARK: - 捲動

    /// CGEvent 的捲動階段（`CGScrollPhase`）。
    private enum ScrollEvent {
        static let began: Int64 = 1
        static let changed: Int64 = 2
        static let ended: Int64 = 4
    }

    /// 手機送的是「內容跟著手指走」；系統設定關掉「自然捲動」時方向相反，跟實體觸控板一樣。
    private var scrollDirection: Double {
        UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool == false ? -1 : 1
    }

    private func scroll(dx: Double, dy: Double, phase: Int64) {
        let direction = scrollDirection
        let x = dx * direction + scrollRemainder.x
        let y = dy * direction + scrollRemainder.y
        let wheelX = Int32(x.rounded(.towardZero))
        let wheelY = Int32(y.rounded(.towardZero))
        scrollRemainder = CGPoint(x: x - Double(wheelX), y: y - Double(wheelY))
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: wheelY, wheel2: wheelX, wheel3: 0) else { return }
        // 標成連續捲動並帶階段，App 才會當成觸控板：平滑捲動、到底回彈
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.post(tap: .cghidEventTap)
    }

    /// 手指離開後繼續滑一段：對 App 來說就像手指還在動，慢慢變小，停下來才結束。
    ///
    /// 不用系統的慣性階段（`scrollWheelEventMomentumPhase`）：2026-11-07 實測 TextEdit 只吃第一筆就不動了，
    /// 事件的階段和數值都對（開始、103 筆繼續、結束），NSScrollView 就是不接受模擬的慣性。
    private func endScroll(vx: Double, vy: Double) {
        guard var momentum = ScrollMomentum(vx: vx, vy: vy) else {
            finishScroll()
            return
        }
        momentumTask = Task { [weak self] in
            let interval = 1.0 / 60
            while !Task.isCancelled, let step = momentum.step(elapsed: interval) {
                self?.scroll(dx: step.dx, dy: step.dy, phase: ScrollEvent.changed)
                try? await Task.sleep(for: .seconds(interval))
            }
            guard !Task.isCancelled else { return }
            self?.finishScroll()
            self?.momentumTask = nil
        }
    }

    private func stopMomentum() {
        guard let momentumTask else { return }
        momentumTask.cancel()
        self.momentumTask = nil
        finishScroll()
    }

    private func finishScroll() {
        scroll(dx: 0, dy: 0, phase: ScrollEvent.ended)
        scrollRemainder = .zero
    }

    // MARK: - 鍵盤

    private static func flags(_ modifiers: InputModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        return flags
    }

    private static func keyCode(_ key: InputKey) -> (code: CGKeyCode, flags: CGEventFlags) {
        // 方向鍵與功能鍵實體鍵盤本來就帶這些旗標；沒帶的話 ⌃↑ 這類系統快捷鍵不會動作
        let arrow: CGEventFlags = [.maskSecondaryFn, .maskNumericPad]
        let function: CGEventFlags = .maskSecondaryFn
        return switch key {
        case .returnKey: (36, [])
        case .tab: (48, [])
        case .space: (49, [])
        case .delete: (51, [])
        case .escape: (53, [])
        case .forwardDelete: (117, function)
        case .home: (115, function)
        case .end: (119, function)
        case .pageUp: (116, function)
        case .pageDown: (121, function)
        case .left: (123, arrow)
        case .right: (124, arrow)
        case .down: (125, arrow)
        case .up: (126, arrow)
        }
    }

    private func press(_ key: InputKey, modifiers: InputModifiers) {
        let (code, extra) = Self.keyCode(key)
        press(code: code, flags: extra.union(Self.flags(modifiers)))
    }

    private func press(character: String, modifiers: InputModifiers) {
        guard let key = KeyboardLayout.key(for: character) else { return }
        press(code: key.code, flags: Self.flags(modifiers).union(key.needsShift ? .maskShift : []))
    }

    private func press(code: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    /// 打字：把文字本身放進事件，不經過鍵碼，所以中文、emoji 都打得出來。
    ///
    /// 2026-11-07 在 macOS 26.7 實測：Rime 在中文模式時，真實鍵碼會進組字，帶文字的事件會直接穿過輸入法，
    /// 原樣打進 TextEdit，所以不必像 `PresenterKeys.goTo` 那樣先換成英文鍵盤，選單列也不會閃。
    private func type(_ text: String) {
        let lines = text.replacing("\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { press(.returnKey, modifiers: []) }
            for chunk in Self.chunks(of: line) { post(chunk) }
        }
    }

    /// 一個事件最多帶 20 個 UTF-16 單位（`keyboardSetUnicodeString` 的限制），切的時候不切斷字元。
    private static func chunks(of text: Substring) -> [[UniChar]] {
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        for character in text {
            let units = Array(String(character).utf16)
            if !current.isEmpty, current.count + units.count > 20 {
                chunks.append(current)
                current = []
            }
            current += units
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private func post(_ units: [UniChar]) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - 三指滑動

    /// 系統預設的快捷鍵（系統設定 › 鍵盤 › 鍵盤快速鍵 › Mission Control）。
    private func perform(_ gesture: SystemGesture) {
        let key: InputKey = switch gesture {
        case .missionControl: .up
        case .appExpose: .down
        case .previousSpace: .left
        case .nextSpace: .right
        }
        press(key, modifiers: .control)
    }
}

/// 快捷鍵的字元對應到哪個鍵：⌘C 的 C 在 Dvorak 鍵盤上不是同一個鍵，要照目前的鍵盤配置找。
enum KeyboardLayout {
    private static var cache: (id: String, keys: [String: (code: CGKeyCode, needsShift: Bool)])?

    static func key(for character: String) -> (code: CGKeyCode, needsShift: Bool)? {
        let keys = currentKeys()
        // 手機鍵盤句首自動大寫：字母不分大小寫，要 ⇧ 的話手機會另外帶修飾鍵
        return keys[character.lowercased()] ?? keys[character]
    }

    private static func currentKeys() -> [String: (code: CGKeyCode, needsShift: Bool)] {
        let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().takeRetainedValue()
        let id = property(layout, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        if let cache, cache.id == id { return cache.keys }
        var keys: [String: (code: CGKeyCode, needsShift: Bool)] = [:]
        if let raw = property(layout, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            data.withUnsafeBytes { buffer in
                guard let pointer = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
                for needsShift in [false, true] {
                    for code in CGKeyCode(0)..<128 {
                        guard let text = translate(code, shift: needsShift, layout: pointer), keys[text] == nil else { continue }
                        keys[text] = (code, needsShift)
                    }
                }
            }
        }
        cache = (id, keys)
        return keys
    }

    private static func property(_ source: TISInputSource, _ key: CFString) -> UnsafeMutableRawPointer? {
        TISGetInputSourceProperty(source, key)
    }

    private static func translate(_ code: CGKeyCode, shift: Bool, layout: UnsafePointer<UCKeyboardLayout>) -> String? {
        var deadKeys: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let modifiers: UInt32 = shift ? UInt32(shiftKey >> 8) : 0
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), modifiers, UInt32(LMGetKbdType()),
                                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, characters.count, &length, &characters)
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }
}
