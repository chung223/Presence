import Foundation

/// 手指在觸控區上的位置，單位是點。
public struct TrackpadTouch: Equatable, Sendable {
    public var id: Int
    public var x: Double
    public var y: Double

    public init(id: Int, x: Double, y: Double) {
        self.id = id
        self.x = x
        self.y = y
    }
}

/// 手機螢幕比 Mac 小很多，要能慢慢對準按鈕，也要滑一下就橫跨整個螢幕：手指越快，游標走得越遠。
public enum PointerAcceleration {
    public static let slowest = 1.2
    public static let fastest = 5.0
    /// 手指速度（點／秒）低於這個就是最慢的倍率，高於下一個就是最快的倍率，中間平滑過渡。
    private static let slowSpeed = 60.0
    private static let fastSpeed = 900.0

    public static func gain(speed: Double) -> Double {
        let t = min(max((speed - slowSpeed) / (fastSpeed - slowSpeed), 0), 1)
        return slowest + (fastest - slowest) * t * t * (3 - 2 * t)
    }
}

/// 把手指的位置變成觸控板的操作，規則跟 Mac 的觸控板一樣：
/// 一指移動、點一下是左鍵、兩指點是右鍵、兩指捲動（放開後繼續滑）、三指上下左右是 Mission Control 與切換桌面、
/// 點一下馬上再按住滑動是拖曳（`tapToDrag`，預設關：Mac 的觸控板預設也沒有，點完馬上移動游標很容易誤觸）。
///
/// 只處理手指的位置和時間，不碰 UIKit，才測得到手感相關的規則。
public struct TrackpadGestures: Sendable {
    /// 游標速度的倍率（手機設定）。
    public var trackingSpeed = 1.0
    /// 點一下馬上再按住滑動算不算拖曳（手機設定）。關掉時要拖曳就按住畫面下方的左鍵再滑。
    public var tapToDrag = false
    /// 點一下算不算點擊（手機設定）。關掉時一指點、兩指點都不算，只有畫面下方的左右鍵才是點擊：
    /// 手指只是放上去或碰到的人不會誤點，跟 Mac 觸控板的預設一樣。關掉時也不會有「點一下再拖曳」。
    public var tapToClick = true

    /// 按下到放開在這個時間內才算點一下。
    private static let tapDuration = 0.25
    /// 手指移動超過這個距離就不算點一下。
    private static let tapSlop = 8.0
    /// 上一次點完之後，在這個時間與距離內再按下，才可能是連點或拖曳。
    /// 2026-12-19 從 0.3 秒縮短：點完馬上移動游標的人會被當成拖曳。
    private static let doubleTapWindow = 0.2
    private static let doubleTapDistance = 40.0
    /// 兩指移動超過這個距離才開始捲動。
    private static let scrollSlop = 6.0
    /// 三指移動超過這個距離才算滑動。
    private static let swipeDistance = 44.0
    /// 捲動的距離比手指移動的距離多幾倍：手機的觸控區小，一比一要滑很多次。
    private static let scrollGain = 2.0
    /// 放開前手指停了這麼久，就是停住了，不要繼續滑。
    private static let momentumPause = 0.1
    /// 放開後多久內碰到觸控區要停掉慣性（Mac 上的慣性不會滑比這更久）。
    private static let momentumLifetime = 4.0

    private struct Point: Sendable {
        var x, y: Double

        func distance(to other: Point) -> Double { hypot(x - other.x, y - other.y) }
    }

    private enum Mode: Sendable {
        case idle
        /// 手指按著，還不知道要做什麼。
        case undecided
        case moving, dragging, scrolling
        /// 這次手勢做完了，等手指全部離開，其間的移動都不算。
        case finished
    }

    private var mode = Mode.idle
    private var startTime = 0.0
    /// 這次手勢最多幾隻手指（兩指點一下時，手指不會同時離開）。
    private var fingers = 0
    private var canTap = true
    private var canDrag = false
    /// 每隻手指按下的位置，用來判斷是不是點一下。
    private var origins: [Int: Point] = [:]
    /// 拖曳時跟著的手指：中途多放一隻手指不影響。
    private var primary: Int?
    /// 上一次處理時的位置（一隻手指的位置或幾隻手指的中心）與手指數；手指數一變就重新算起，免得游標跳一下。
    private var anchor: Point?
    private var anchorTime = 0.0
    private var anchorFingers = 0
    private var speed = 0.0
    private var velocity = Point(x: 0, y: 0)
    private var lastScrollTime = 0.0
    private var lastTap: (time: Double, at: Point)?
    private var momentumUntil = 0.0

    public init() {}

    /// 手指有變化時呼叫，傳目前所有按著的手指（都離開了就傳空陣列）。回傳要送給 Mac 的事件。
    public mutating func update(_ touches: [TrackpadTouch], at time: TimeInterval) -> [InputEvent] {
        guard !touches.isEmpty else { return lift(at: time) }
        var events: [InputEvent] = []
        if mode == .idle { begin(touches, at: time, events: &events) }

        for touch in touches where origins[touch.id] == nil {
            origins[touch.id] = Point(x: touch.x, y: touch.y)
        }
        fingers = max(fingers, touches.count)
        if canTap, touches.contains(where: { touch in
            origins[touch.id].map { $0.distance(to: Point(x: touch.x, y: touch.y)) > Self.tapSlop } ?? false
        }) {
            canTap = false
        }

        // 拖曳只跟著第一隻手指，後來多放的手指不影響
        if mode == .dragging {
            if let finger = touches.first(where: { $0.id == primary }) ?? touches.first {
                primary = finger.id
                appendMove(to: Point(x: finger.x, y: finger.y), at: time, events: &events)
            }
            return events
        }

        let position = Self.center(of: touches)
        if touches.count != anchorFingers {
            fingersChanged(to: touches.count, at: time, events: &events)
            anchor = position
            anchorTime = time
            anchorFingers = touches.count
            return events
        }

        switch mode {
        case .undecided: decide(touches, position: position, at: time, events: &events)
        case .moving: appendMove(to: position, at: time, events: &events)
        case .scrolling: appendScroll(to: position, phase: .changed, at: time, events: &events)
        case .idle, .dragging, .finished: break
        }
        return events
    }

    /// 系統把觸控收走（來電、切到背景）或畫面要關了：放開按住的鍵，這次手勢不算。
    public mutating func cancel() -> [InputEvent] {
        var events: [InputEvent] = []
        switch mode {
        case .dragging: events.append(.button(.left, down: false))
        case .scrolling: events.append(.scrollEnded(vx: 0, vy: 0))
        case .idle, .undecided, .moving, .finished: break
        }
        reset()
        return events
    }

    // MARK: - 手勢的開始與結束

    private mutating func begin(_ touches: [TrackpadTouch], at time: TimeInterval, events: inout [InputEvent]) {
        if time < momentumUntil {
            events.append(.stopScrolling)
            momentumUntil = 0
        }
        mode = .undecided
        startTime = time
        fingers = 0
        canTap = true
        primary = touches.first?.id
        let position = Self.center(of: touches)
        anchor = position
        anchorTime = time
        anchorFingers = touches.count
        speed = 0
        canDrag = tapToDrag && touches.count == 1 && lastTap.map {
            time - $0.time <= Self.doubleTapWindow && $0.at.distance(to: position) <= Self.doubleTapDistance
        } ?? false
    }

    private mutating func lift(at time: TimeInterval) -> [InputEvent] {
        var events: [InputEvent] = []
        switch mode {
        case .undecided where tapToClick && canTap && time - startTime <= Self.tapDuration:
            if fingers == 1 {
                events.append(.click(.left))
                if let anchor { lastTap = (time, anchor) }
            } else if fingers == 2 {
                events.append(.click(.right))
            }
        case .dragging:
            events.append(.button(.left, down: false))
        case .scrolling:
            events.append(endScroll(at: time))
        case .idle, .undecided, .moving, .finished:
            break
        }
        reset()
        return events
    }

    private mutating func reset() {
        mode = .idle
        origins = [:]
        primary = nil
        anchor = nil
        anchorFingers = 0
        canDrag = false
    }

    // MARK: - 判斷

    /// 手指數變了：只決定下一步，移動量從下一次才開始算。
    private mutating func fingersChanged(to count: Int, at time: TimeInterval, events: inout [InputEvent]) {
        switch mode {
        case .moving where count >= 2:
            mode = .undecided
            canTap = false
        case .scrolling:
            // 放開一隻手指：捲動結束，剩下的手指不要變成移動游標
            events.append(endScroll(at: time))
            mode = count >= 3 ? .undecided : .finished
            canTap = false
        default:
            break
        }
    }

    private mutating func decide(_ touches: [TrackpadTouch], position: Point, at time: TimeInterval, events: inout [InputEvent]) {
        guard let anchor else { return }
        let moved = position.distance(to: anchor)
        switch touches.count {
        case 1:
            // 兩指點一下時先離開的那隻手指：等另一隻離開
            guard fingers == 1, !canTap else { return }
            if canDrag {
                mode = .dragging
                events.append(.button(.left, down: true))
            } else {
                mode = .moving
            }
            self.anchor = position
            anchorTime = time
        case 2:
            guard moved > Self.scrollSlop else { return }
            mode = .scrolling
            canTap = false
            velocity = Point(x: 0, y: 0)
            appendScroll(to: position, phase: .began, at: time, events: &events)
        default:
            guard moved > Self.swipeDistance else { return }
            let dx = position.x - anchor.x
            let dy = position.y - anchor.y
            let gesture: SystemGesture = abs(dy) >= abs(dx) ? (dy < 0 ? .missionControl : .appExpose)
                                                            : (dx < 0 ? .nextSpace : .previousSpace)
            events.append(.gesture(gesture))
            mode = .finished
            canTap = false
        }
    }

    // MARK: - 移動與捲動

    private mutating func appendMove(to position: Point, at time: TimeInterval, events: inout [InputEvent]) {
        guard let anchor else { return }
        let dx = position.x - anchor.x
        let dy = position.y - anchor.y
        let elapsed = max(time - anchorTime, 0.001)
        self.anchor = position
        anchorTime = time
        guard dx != 0 || dy != 0 else { return }
        // 觸控的時間間隔不平均，算出來的速度會跳；抹平一點，游標才不會忽快忽慢
        speed = speed * 0.6 + hypot(dx, dy) / elapsed * 0.4
        let gain = PointerAcceleration.gain(speed: speed) * trackingSpeed
        events.append(.move(dx: dx * gain, dy: dy * gain))
    }

    private mutating func appendScroll(to position: Point, phase: ScrollPhase, at time: TimeInterval, events: inout [InputEvent]) {
        guard let anchor else { return }
        let dx = (position.x - anchor.x) * Self.scrollGain
        let dy = (position.y - anchor.y) * Self.scrollGain
        let elapsed = max(time - anchorTime, 0.001)
        self.anchor = position
        anchorTime = time
        velocity = Point(x: velocity.x * 0.7 + dx / elapsed * 0.3, y: velocity.y * 0.7 + dy / elapsed * 0.3)
        lastScrollTime = time
        events.append(.scroll(dx: dx, dy: dy, phase: phase))
    }

    private mutating func endScroll(at time: TimeInterval) -> InputEvent {
        guard time - lastScrollTime <= Self.momentumPause else { return .scrollEnded(vx: 0, vy: 0) }
        momentumUntil = time + Self.momentumLifetime
        return .scrollEnded(vx: velocity.x, vy: velocity.y)
    }

    private static func center(of touches: [TrackpadTouch]) -> Point {
        let count = Double(max(touches.count, 1))
        return Point(x: touches.reduce(0) { $0 + $1.x } / count, y: touches.reduce(0) { $0 + $1.y } / count)
    }
}

/// 手機上的文字變了，Mac 那邊要怎麼改才一樣：從最後刪掉幾個字，再打上新的字。
///
/// 手機的輸入法（注音、聽寫、自動修正）都在手機上做完，Mac 只收結果，所以用「改之前」和「改之後」比對。
/// 字數用 `Character` 算：Mac 的 Delete 鍵一次刪一個字，不是一個位元組。
public struct TextChange: Equatable, Sendable {
    public var deletions: Int
    public var insertion: String

    public init(deletions: Int, insertion: String) {
        self.deletions = deletions
        self.insertion = insertion
    }

    public init(from old: String, to new: String) {
        let common = zip(old, new).prefix { $0 == $1 }.count
        self.init(deletions: old.count - common, insertion: String(new.dropFirst(common)))
    }

    public var isEmpty: Bool { deletions == 0 && insertion.isEmpty }

    public var events: [InputEvent] {
        var events = [InputEvent](repeating: .key(.delete, []), count: deletions)
        if !insertion.isEmpty { events.append(.text(insertion)) }
        return events
    }
}
