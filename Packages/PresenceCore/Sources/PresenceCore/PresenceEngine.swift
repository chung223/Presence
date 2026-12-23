import Foundation

public enum DepartureReason: String, Sendable, Codable {
    /// 訊號持續低於鎖定門檻
    case weakSignal
    /// 完全收不到訊號
    case signalLost
}

public enum Presence: Sendable, Equatable {
    /// 剛啟動、睡眠醒來、藍牙關閉或換了裝置：還沒有足夠的新樣本。
    case unknown
    case near
    /// 訊號低於鎖定門檻，倒數中。
    case leaving(since: Date)
    case away(DepartureReason, since: Date)
}

public enum PresenceChange: Sendable, Equatable {
    /// 剛判定為離開：可以鎖定。
    case departed(DepartureReason)
    /// 剛回到夠近、可以解鎖的距離：可以嘗試解鎖。
    case arrived
}

/// 判斷手機在不在附近。純邏輯、不碰系統，時間一律由外部傳入。
///
/// 規則：
/// - 解鎖要看 `canUnlock`：視窗內至少有 `minimumSamples` 筆樣本，而且中位數達到解鎖門檻。
///   單筆異常的強訊號不會觸發解鎖。
/// - `.arrived` 只會在「真的離開過」之後觸發一次：訊號低於鎖定門檻、判定離開、或重設，才會重新允許。
///   這樣人在座位上自己鎖定時，訊號在門檻附近抖動不會讓它馬上解鎖。
/// - 判定離開時寧可早一點：樣本稀疏時也會倒數；判定靠近時寧可保守：一定要有足夠的樣本。
///   樣本太稀疏（手錶放下時大約 5 到 10 秒才一筆）時，改看 `sparseWindow` 內最近的幾筆，
///   但最新一筆一定要是剛收到的，舊的訊號不算你還在。
/// - 樣本稀疏時，倒數到了還要多一個證據才判定離開（見 `isDepartureConfirmed`）：
///   手錶剛好有一筆被身體擋住，不該就這樣鎖上。樣本夠密的裝置不受影響。
/// - `reset` 會清空所有樣本，之後必須收到新的樣本才能再解鎖，避免沿用睡眠前的狀態。
public struct PresenceEngine: Sendable {
    /// 最後一筆收到時夠近、之後只是安靜：這麼多秒內仍算你還在（見 `stillHere`）。
    public static let quietGrace: TimeInterval = 8
    /// 複查時要連這麼久的中位數都夠強，才算真的待在這裡（見 `stillHere`）。
    /// 比「等 5 秒＋判定用的 4 秒」再長一點，走近之前的弱訊號才會算進來，擋得住只是路過的人。
    public static let dwellWindow: TimeInterval = 11
    /// 倒數到了但證據不夠時，最多再等這麼久就一定判定離開。
    public static let maximumExtraWait: TimeInterval = 20
    /// 一次斷很久不代表平常就這麼稀疏，算平均時單次最多算這麼多秒。
    private static let maximumGap: TimeInterval = 12
    /// 訊號送到時可能比上一次檢查早一點點；差超過這麼多秒才當作系統時間被往回調。
    private static let clockTolerance: TimeInterval = 5

    public private(set) var settings: ProximitySettings
    public private(set) var presence: Presence = .unknown
    public private(set) var lastSampleAt: Date?
    /// 最近收到的那一筆（沒有濾波）。
    public private(set) var latestRSSI: Int?
    private var previousRSSI: Int?
    /// 平常隔多久收到一筆（移動平均）。手機亮著大約 1 秒，手錶放下時 5 到 10 秒。
    /// 這是裝置的習慣，不是當下的狀態，所以 `reset` 不清掉。
    public private(set) var typicalGap: TimeInterval = 1
    /// 最後一筆收到時證據足以解鎖，就是那一筆的時間；最後一筆收到時證據不夠是 nil。
    private var provenAt: Date?
    /// 收過幾筆有效的訊號，用來分辨有沒有新的一筆。
    private(set) var receivedCount = 0
    /// 重設之後有沒有真的在附近過。沒有的話，「離開」只代表它本來就放在別處。
    private(set) var hasBeenNear = false
    private var window: RSSIWindow
    /// 判斷靠近用：保留比較久，給樣本稀疏的裝置用。
    private var arrivalWindow: RSSIWindow
    private var evaluatedAt: Date
    private var unknownSince: Date
    private var arrivalArmed = true

    public init(settings: ProximitySettings = .default, now: Date) {
        let s = settings.normalized()
        self.settings = s
        self.window = RSSIWindow(duration: s.filterWindow)
        self.arrivalWindow = RSSIWindow(duration: s.sparseWindow)
        self.evaluatedAt = now
        self.unknownSince = now
    }

    /// 濾波後的訊號強度；視窗內沒有樣本時是 nil。
    public var smoothedRSSI: Int? { window.median }

    public var sampleCount: Int { window.count }

    /// 證據足以解鎖：樣本夠多、而且中位數達到解鎖門檻。
    public var canUnlock: Bool {
        guard settings.unlockRSSI != nil, let median = arrivalMedian else { return false }
        return median >= settings.arrivalThreshold
    }

    /// 等手錶、等 iPhone 之後複查「人還在不在」。跟 `canUnlock` 差在容許安靜：
    /// 手錶 5 到 10 秒才一筆，等完 5 秒最新一筆幾乎一定過期，只看 `canUnlock` 會永遠解不開。
    /// 放寬的只有「沒有新消息」，而且最後一筆本身要夠強：最後一筆偏弱之後就沒了，多半是走掉了。
    /// 之後又收到訊號，就照新的算。
    /// - Parameter needsDwell: 連最近 `dwellWindow` 秒的中位數也要夠強。樣本太稀疏時看不出來，就不管這一條。
    public func stillHere(at now: Date, needsDwell: Bool = false) -> Bool {
        var current = self
        current.tick(at: now)
        let threshold = settings.arrivalThreshold
        if needsDwell, let median = current.arrivalWindow.median(within: Self.dwellWindow, of: now, minimum: settings.minimumSamples),
           median < threshold { return false }
        if current.canUnlock { return true }
        guard let provenAt = current.provenAt, let latestRSSI, latestRSSI >= threshold else { return false }
        return now.timeIntervalSince(provenAt) <= Self.quietGrace
    }

    /// 已經多久沒收到訊號；從沒收到過就從開始監控（或重設）算起。
    public func silence(at now: Date) -> TimeInterval {
        now.timeIntervalSince(lastSampleAt ?? unknownSince)
    }

    /// 判斷「靠近」用的中位數。樣本夠密就看濾波視窗；太稀疏就看最近 `minimumSamples` 筆，
    /// 但都要在 `sparseWindow` 內，而且最新一筆要在濾波視窗內。證據不夠時是 nil。
    public var arrivalMedian: Int? {
        let needed = settings.minimumSamples
        if window.count >= needed { return window.median }
        guard let latest = arrivalWindow.latest,
              evaluatedAt.timeIntervalSince(latest.at) <= settings.filterWindow else { return nil }
        return arrivalWindow.median(ofLast: needed)
    }

    public mutating func update(settings newSettings: ProximitySettings) {
        let s = newSettings.normalized()
        // 舊門檻下成立的證據，不能拿來過新的門檻
        if s != settings { provenAt = nil }
        settings = s
        window.duration = s.filterWindow
        arrivalWindow.duration = s.sparseWindow
    }

    /// 收到一筆 RSSI。
    @discardableResult
    public mutating func record(rssi: Int, at now: Date) -> PresenceChange? {
        moveClocksIfSetBack(to: now)
        guard RSSIWindow.isValid(rssi) else { return evaluate(now: now) }
        if let last = lastSampleAt {
            let gap = min(max(now.timeIntervalSince(last), 0), Self.maximumGap)
            typicalGap += (gap - typicalGap) * 0.15
        }
        window.add(rssi, at: now)
        arrivalWindow.add(rssi, at: now)
        previousRSSI = latestRSSI
        latestRSSI = rssi
        lastSampleAt = now
        receivedCount += 1
        let change = evaluate(now: now)
        provenAt = canUnlock ? now : nil
        return change
    }

    /// 定時呼叫（建議每秒一次），處理倒數與訊號逾時。
    @discardableResult
    public mutating func tick(at now: Date) -> PresenceChange? {
        moveClocksIfSetBack(to: now)
        window.prune(now: now)
        arrivalWindow.prune(now: now)
        return evaluate(now: now)
    }

    /// 回到「未知」並清空樣本：啟動、睡眠醒來、藍牙關閉、換裝置時呼叫。
    public mutating func reset(at now: Date) {
        window.removeAll()
        arrivalWindow.removeAll()
        presence = .unknown
        lastSampleAt = nil
        latestRSSI = nil
        previousRSSI = nil
        provenAt = nil
        hasBeenNear = false
        unknownSince = now
        evaluatedAt = now
        arrivalArmed = true
    }

    /// 系統時間被往回調（校時、手動改時間）時，之前記下的時間都變成「未來」：離開的倒數會停住不鎖，
    /// 舊的強訊號也一直不過期。所以手上的證據作廢，倒數與安靜的時間跟著往回移、接著算；在不在附近的結論不變。
    private mutating func moveClocksIfSetBack(to now: Date) {
        let back = evaluatedAt.timeIntervalSince(now)
        guard back > Self.clockTolerance else { return }
        window.removeAll()
        arrivalWindow.removeAll()
        provenAt = nil
        lastSampleAt = lastSampleAt?.addingTimeInterval(-back)
        unknownSince = unknownSince.addingTimeInterval(-back)
        switch presence {
        case .leaving(let since): presence = .leaving(since: since.addingTimeInterval(-back))
        case .away(let reason, let since): presence = .away(reason, since: since.addingTimeInterval(-back))
        case .unknown, .near: break
        }
        evaluatedAt = now
    }

    /// 倒數到了，證據夠不夠判定離開。視窗內樣本夠多就照中位數，不多等。
    /// 不夠多時（手錶、螢幕關著的手機），一筆弱訊號可能只是剛好被身體擋住，所以要
    /// 連續兩筆都弱，或弱了一筆之後安靜得比平常久。
    private func isDepartureConfirmed(since: Date, at now: Date) -> Bool {
        if window.count >= settings.minimumSamples { return true }
        if now.timeIntervalSince(since) >= settings.lockDelay + Self.maximumExtraWait { return true }
        let departure = settings.departureThreshold
        if let latestRSSI, let previousRSSI, latestRSSI < departure, previousRSSI < departure { return true }
        return silence(at: now) >= max(settings.lockDelay, 2 * typicalGap)
    }

    private mutating func evaluate(now: Date) -> PresenceChange? {
        evaluatedAt = now
        defer { if presence == .near { hasBeenNear = true } }
        let lastHeard = lastSampleAt ?? unknownSince
        if now.timeIntervalSince(lastHeard) >= settings.signalTimeout {
            arrivalArmed = true
            provenAt = nil
            if case .away = presence { return nil }
            presence = .away(.signalLost, since: now)
            return .departed(.signalLost)
        }

        let median = window.median
        let departure = settings.departureThreshold

        switch presence {
        case .unknown:
            if let evidence = arrivalMedian {
                presence = evidence >= departure ? .near : .leaving(since: now)
            } else if let median, median < departure,
                      now.timeIntervalSince(unknownSince) >= settings.filterWindow * 2 {
                // 樣本稀疏但都很弱：不能一直停在未知，否則永遠不會鎖定
                presence = .leaving(since: now)
            }
        case .near:
            if let median, median < departure { presence = .leaving(since: now) }
        case .leaving(let since):
            if let median, median >= departure {
                presence = .near
            } else if now.timeIntervalSince(since) >= settings.lockDelay, isDepartureConfirmed(since: since, at: now) {
                // 視窗內沒有樣本也照樣倒數：收不到強訊號就是還在離開
                presence = .away(.weakSignal, since: now)
                provenAt = nil
                arrivalArmed = true
                return .departed(.weakSignal)
            }
        case .away:
            // 離開後要回到解鎖門檻以上才算回來（遲滯），不是只超過鎖定門檻
            if let evidence = arrivalMedian, evidence >= settings.arrivalThreshold { presence = .near }
        }

        if let median, median < departure { arrivalArmed = true }
        if arrivalArmed, canUnlock {
            arrivalArmed = false
            return .arrived
        }
        return nil
    }
}
