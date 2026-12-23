import Foundation

/// 離開倒數現在走到哪，給畫面用。
public enum DepartureCountdown: Sendable, Equatable {
    /// 還要幾秒才算離開。
    case remaining(TimeInterval)
    /// 倒數到 0 了，但訊號太稀疏，還在等下一筆確認。畫面要說「確認中」，不要停在 0 秒。
    case confirming
}

/// 判斷能不能解鎖時看的數字，給解鎖紀錄用。
public struct UnlockEvidence: Sendable, Equatable {
    public let device: UUID
    public let median: Int
    public let threshold: Int
}

/// 同時監控多台裝置（例如 iPhone 和 Apple Watch）。
///
/// - 每台裝置有自己的 `PresenceEngine` 和門檻（手錶的訊號通常比手機弱）。
/// - `.anyNear`（預設）：任一台在附近就算你在，全部離開才鎖。
///   合併狀態的優先順序：在附近 > 離開中 > 未知 > 離開。
/// - `.allNear`：每一台都要在附近，任一台離開就鎖。
///   優先順序反過來：離開 > 離開中 > 未知 > 在附近。
/// - 「走回來」以整組為準：整組判定離開過（或重設）之後，第一次證據足以解鎖時回報一次。
///   某一台在門檻附近抖動不會讓已經在座位上的你被解鎖。
/// - `.anyNear` 時，一台剛離開、另一台同時安靜下來，就當作兩台一起走了（見 `updateFollowers`）。
public struct PresenceGroup: Sendable {
    public enum Policy: String, Sendable, Codable, CaseIterable {
        case anyNear
        case allNear
    }

    public private(set) var engines: [UUID: PresenceEngine] = [:]
    public var policy: Policy
    private var wasAway = false
    private var arrivalArmed = true
    /// 上次回報「走回來」的時間。
    private var arrivedAt: Date?

    /// 跟著別台一起算離開的裝置：它自己沒送出弱訊號，只是安靜。
    private struct Follower: Sendable {
        let since: Date
        /// 當時收過幾筆，之後變多才是有新的訊號。
        let receivedCount: Int
    }
    private var followers: [UUID: Follower] = [:]

    /// 另一台離開後這麼久以內才算「差不多同時走」；更久代表它本來就放在別處。
    private static let followWindow: TimeInterval = 90
    /// 至少安靜這麼久才跟著算離開。
    private static let followSilence: TimeInterval = 20
    /// 剛回報走回來這麼久以內的複查，不要求「待了一陣子」：只等 1.5 秒的人，那時還包含走過來的弱訊號。
    private static let freshArrival: TimeInterval = 4

    public init(devices: [UUID: ProximitySettings] = [:], policy: Policy = .anyNear, now: Date) {
        self.policy = policy
        configure(devices, now: now)
    }

    /// 加入、移除或更新裝置。新加入的裝置從「未知」開始。
    /// 這裡刻意不更新 `wasAway`：移除裝置後如果整組變成離開，下一次更新就要回報離開。
    public mutating func configure(_ devices: [UUID: ProximitySettings], now: Date) {
        for id in engines.keys where devices[id] == nil {
            engines[id] = nil
            followers[id] = nil
        }
        for (id, settings) in devices {
            if engines[id] == nil {
                engines[id] = PresenceEngine(settings: settings, now: now)
            } else {
                engines[id]?.update(settings: settings)
            }
        }
    }

    public func engine(for id: UUID) -> PresenceEngine? { engines[id] }

    /// 某一台目前算不算在。跟著別台一起離開的也算離開，所以畫面上的「在附近」要看這個，不要直接看引擎。
    public func presence(of id: UUID) -> Presence? {
        guard let engine = engines[id] else { return nil }
        guard policy == .anyNear, let follower = followers[id] else { return engine.presence }
        return .away(.weakSignal, since: follower.since)
    }

    public var presence: Presence {
        let states = engines.keys.compactMap { presence(of: $0) }
        guard states.isEmpty == false else { return .unknown }
        let leavingSince = states.compactMap { state -> Date? in
            if case .leaving(let since) = state { since } else { nil }
        }
        let away = states.compactMap { state -> (DepartureReason, Date)? in
            if case .away(let reason, let since) = state { (reason, since) } else { nil }
        }

        switch policy {
        case .anyNear:
            if states.contains(.near) { return .near }
            // 最晚開始倒數的那台決定什麼時候全部離開
            if let latest = leavingSince.max() { return .leaving(since: latest) }
            if states.contains(.unknown) { return .unknown }
            let last = away.max { $0.1 < $1.1 }!
            return .away(last.0, since: last.1)
        case .allNear:
            // 最早離開的那台就是整組離開的時間
            if let first = away.min(by: { $0.1 < $1.1 }) { return .away(first.0, since: first.1) }
            if let earliest = leavingSince.min() { return .leaving(since: earliest) }
            if states.contains(.unknown) { return .unknown }
            return .near
        }
    }

    public var canUnlock: Bool {
        guard engines.isEmpty == false else { return false }
        switch policy {
        case .anyNear: return engines.values.contains { $0.canUnlock }
        case .allNear: return engines.values.allSatisfy { $0.canUnlock }
        }
    }

    /// 等手錶、等 iPhone 之後的複查：人還在不在（見 `PresenceEngine.stillHere`）。
    ///
    /// 除了剛走回來的那幾秒，還要求最近一段時間都夠強。等了 5 秒才查、重試、按鍵叫醒螢幕，都多給了一次機會，
    /// 人在隔壁房、訊號剛好在門檻上下跳時，試越多次越容易被解開；真的坐在這裡的人，這一條幾乎都過得了。
    public func stillHere(at now: Date) -> Bool {
        guard engines.isEmpty == false else { return false }
        let sinceArrival = arrivedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let needsDwell = !(0...Self.freshArrival).contains(sinceArrival)
        switch policy {
        case .anyNear: return engines.values.contains { $0.stillHere(at: now, needsDwell: needsDwell) }
        case .allNear: return engines.values.allSatisfy { $0.stillHere(at: now, needsDwell: needsDwell) }
        }
    }

    /// 離解鎖門檻最近（或超過最多）的那台。最近沒有足夠的樣本時是 nil。
    public var unlockEvidence: UnlockEvidence? {
        engines.compactMap { id, engine -> UnlockEvidence? in
            guard let threshold = engine.settings.unlockRSSI, let median = engine.arrivalMedian else { return nil }
            return UnlockEvidence(device: id, median: median, threshold: threshold)
        }
        .max { $0.median - $0.threshold < $1.median - $1.threshold }
    }

    /// 這次因為訊號弱而判定離開的裝置，當時的訊號（給 `LockCorrection` 用）。只是跟著安靜的那台不算在內；
    /// 早就不在的也不算：手機整天放別的房間、手錶誤鎖時，把手機的門檻也放寬，之後手機在別的房間也會算「在」，就不鎖了。
    public var weakReadings: [UUID: Int] {
        guard case .away(_, let groupSince) = presence else { return [:] }
        return engines.compactMapValues { engine in
            guard engine.hasBeenNear, case .away(.weakSignal, let since) = engine.presence,
                  abs(groupSince.timeIntervalSince(since)) <= Self.followWindow else { return nil }
            return engine.smoothedRSSI ?? engine.latestRSSI
        }
    }

    /// 離開倒數；不是「離開中」時是 nil。
    public func departureCountdown(at now: Date) -> DepartureCountdown? {
        guard case .leaving(let since) = presence else { return nil }
        let remaining = lockDelay - now.timeIntervalSince(since)
        return remaining > 0 ? .remaining(remaining) : .confirming
    }

    /// 最晚開始倒數的裝置要等多久才會離開；給畫面顯示倒數用。
    public var lockDelay: TimeInterval {
        engines.values.map(\.settings.lockDelay).max() ?? 0
    }

    @discardableResult
    public mutating func record(device id: UUID, rssi: Int, at now: Date) -> PresenceChange? {
        guard engines[id] != nil else { return nil }
        engines[id]?.record(rssi: rssi, at: now)
        updateFollowers(at: now)
        return combine(at: now)
    }

    @discardableResult
    public mutating func tick(at now: Date) -> PresenceChange? {
        for id in engines.keys {
            engines[id]?.tick(at: now)
        }
        updateFollowers(at: now)
        return combine(at: now)
    }

    public mutating func reset(at now: Date) {
        for id in engines.keys {
            engines[id]?.reset(at: now)
        }
        followers.removeAll()
        wasAway = false
        arrivalArmed = true
        arrivedAt = nil
    }

    /// 帶著手機和手錶走開時，手錶常常一筆弱訊號都沒送就安靜了，會一直算「在附近」到 60 秒逾時，
    /// 這段時間 Mac 是開著的。所以有一台剛從附近離開、這台又安靜得比平常久，就當作一起走了。
    ///
    /// 限定「剛從附近離開」：手機整天放在別的房間、手錶在座位上安靜一下，不能因此鎖住。
    /// 兩台都只是安靜時不適用，維持原本的逾時。
    private mutating func updateFollowers(at now: Date) {
        guard policy == .anyNear else {
            followers.removeAll()
            return
        }
        // 算離開之後要等它自己送來夠強的訊號才算回來，不會時間一過又變回在附近。
        // 弱訊號只是證實它走了；這時放掉會讓倒數重來、離開回報兩次
        for (id, follower) in followers {
            guard let engine = engines[id], engine.receivedCount != follower.receivedCount,
                  let latest = engine.latestRSSI, latest >= engine.settings.departureThreshold else { continue }
            followers[id] = nil
        }
        let someoneJustLeft = engines.values.contains { engine in
            guard engine.hasBeenNear, case .away(.weakSignal, let since) = engine.presence else { return false }
            return now.timeIntervalSince(since) <= Self.followWindow
        }
        guard someoneJustLeft else { return }
        for (id, engine) in engines where followers[id] == nil {
            guard engine.presence == .near || engine.presence == .unknown,
                  engine.silence(at: now) > max(Self.followSilence, 3 * engine.typicalGap) else { continue }
            followers[id] = Follower(since: now, receivedCount: engine.receivedCount)
        }
    }

    private mutating func combine(at now: Date) -> PresenceChange? {
        let current = presence
        let away: Bool
        if case .away = current { away = true } else { away = false }
        defer { wasAway = away }

        if away {
            arrivalArmed = true
            if !wasAway, case .away(let reason, _) = current { return .departed(reason) }
            return nil
        }
        if arrivalArmed, canUnlock {
            arrivalArmed = false
            arrivedAt = now
            return .arrived
        }
        return nil
    }
}
