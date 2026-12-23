import Foundation

/// iPhone 要不要把最新的狀態同步給手錶，以及手錶收到之後要不要採用。
///
/// 系統的同步（`updateApplicationContext`）只留最新一份、整份取代，所以每次都要送完整的：配對、狀態、有沒有 Pro。
/// `WatchSync` 記著最新的三樣；`update` 回傳 `.send` 就送 `latest`，成功後呼叫 `markSent`。
public struct WatchSync: Sendable {
    public struct Package: Sendable, Equatable {
        public var pairing: PairingInfo?
        public var status: LinkStatus?
        /// 還沒讀完購買狀態是 nil，那一包就不要放這個鍵：手錶會以為沒有 Pro。
        public var pro: Bool?

        public init(pairing: PairingInfo? = nil, status: LinkStatus? = nil, pro: Bool? = nil) {
            self.pairing = pairing
            self.status = status
            self.pro = pro
        }
    }

    public enum Decision: Sendable, Equatable {
        case send
        /// 過這麼多秒再問一次 `decision(at:)`；已經在等就不用另外計時。
        case wait(TimeInterval)
        case skip
    }

    /// 音量、最前面的 App 這類小變動，最多這麼久送一次。
    public static let minorInterval: TimeInterval = 5

    public private(set) var latest = Package()
    private var sent: (package: Package, at: Date)?

    public init() {}

    /// 記下最新的內容，回傳要不要送。`status` 或 `pro` 是 nil 表示這次沒有新的，沿用手上的。
    public mutating func update(pairing: PairingInfo?, status: LinkStatus?, pro: Bool?, at now: Date) -> Decision {
        // 換配對或取消配對：上一台 Mac 的狀態不能跟著新的配對送過去
        if pairing != latest.pairing { latest.status = nil }
        latest.pairing = pairing
        if pairing != nil, let status { latest.status = status }
        if let pro { latest.pro = pro }
        return decision(at: now)
    }

    public func decision(at now: Date) -> Decision {
        Self.decide(previous: sent?.package, next: latest, elapsed: sent.map { now.timeIntervalSince($0.at) } ?? .infinity)
    }

    /// 系統收下了才呼叫；手錶 App 沒裝、送失敗就不要記，下次還會再送。
    public mutating func markSent(at now: Date) {
        sent = (latest, now)
    }

    /// 鎖定、暫停、在不在附近、簡報、Pro、配對有變就立刻送：這種一天沒幾次，而且 App 在背景時撐不到 5 秒後。
    /// 以前 5 秒內的第二則直接丟掉，每次自動鎖定後手錶都停在「沒鎖」（鎖上的那則晚 1 秒才來）。
    public static func decide(previous: Package?, next: Package, elapsed: TimeInterval) -> Decision {
        guard let previous else { return .send }
        if Major(previous) != Major(next) { return .send }
        if Minor(previous.status) == Minor(next.status) { return .skip }
        // 時鐘被往回調時 elapsed 是負的，不要因此一直等
        return (0..<minorInterval).contains(elapsed) ? .wait(minorInterval - elapsed) : .send
    }

    private struct Major: Equatable {
        let pairing: PairingInfo?
        let pro: Bool?
        let presence: MacPresence?
        let locked: Bool?
        let pausedUntil: Date?
        let presenter: PresenterSupport?
        let startedAt: Date?
        let minutes: Int?

        init(_ package: Package) {
            pairing = package.pairing
            pro = package.pro
            presence = package.status?.presence
            locked = package.status?.locked
            pausedUntil = package.status?.pausedUntil
            presenter = package.status?.presenter
            startedAt = package.status?.presentationStartedAt
            minutes = package.status?.presentationMinutes
        }
    }

    /// 訊號強度、電量、今天在座多久一直在變，手錶不顯示，不算變動（送的時候照樣帶著）。
    private struct Minor: Equatable {
        let headline: String?
        var volume: MacVolume?
        var frontApp: String?
        var frontAppPresents: Bool?

        init(_ status: LinkStatus?) {
            headline = status?.displayHeadline
            // 手錶只有簡報頁用得到。平常整天在切 App，不要每次都叫醒手錶
            guard let status, status.presenter == .presenting else { return }
            volume = status.volume
            frontApp = status.frontApp
            frontAppPresents = status.frontAppPresents
        }
    }
}

// MARK: - 手錶端

extension WatchSync {
    public struct Held: Sendable, Equatable {
        public var status: LinkStatus?
        public var lastUpdate: Date?
        /// 這次收到的有沒有採用。沒採用就不要再跟著做別的事（例如清掉簡報的旗標）。
        public var applied: Bool
    }

    /// 手錶收到 iPhone 同步來的狀態。打開手錶 App 時系統會交還上次的內容，可能是幾小時前的，所以：
    /// 比手上舊的不採用；更新時間寫 Mac 送出的時間，不是收到的時間。
    /// 換了配對時 `held` 要傳 nil：兩台 Mac 的時間不能互相比。
    public static func receive(_ incoming: LinkStatus, held: LinkStatus?, heldUpdate: Date?, now: Date) -> Held {
        if let held, incoming.sentAt <= held.sentAt,
           // 手上那份的時間在未來：是 Mac 時鐘還沒調好時送的。拿它來比，之後正確的狀態會全部被當成舊的
           held.sentAt.timeIntervalSince(now) <= clockTolerance {
            return Held(status: held, lastUpdate: heldUpdate, applied: false)
        }
        return Held(status: incoming, lastUpdate: min(incoming.sentAt, now), applied: true)
    }

    /// 兩邊時鐘差這麼多以內都當作正常；差超過這個，Mac 本來就不收指令（`ReplayGuard`）。
    static let clockTolerance: TimeInterval = 60

    /// 抬起手腕時，手上的狀態超過這麼久就跟 iPhone 要一次新的。
    public static let refreshAfter: TimeInterval = 15

    public static func needsRefresh(lastUpdate: Date?, now: Date) -> Bool {
        guard let lastUpdate else { return true }
        return now.timeIntervalSince(lastUpdate) >= refreshAfter
    }
}
