import Foundation
import Security
import Synchronization

/// App 與小工具共用的最新狀態，存在共用的鑰匙圈群組（見 SharedStatusStore）。
///
/// 小工具與控制中心不能自己連藍牙，只能顯示 App 存下來的狀態；按下按鈕時，動作交回 App 執行。
public struct SharedStatus: Codable, Sendable, Equatable {
    public var macName: String?
    public var status: LinkStatus?
    /// 寫入時跟 Mac 連著沒有（手錶是指 iPhone 剛同步過來）。
    public var connected: Bool
    public var updatedAt: Date
    /// 這份狀態屬於哪個配對；舊版存的沒有，是 nil。用 `belongs(to:)` 比。
    public var pairingID: UUID?

    public init(macName: String?, status: LinkStatus?, connected: Bool, updatedAt: Date = Date(), pairingID: UUID? = nil) {
        self.macName = macName
        self.status = status
        self.connected = connected
        self.updatedAt = updatedAt
        self.pairingID = pairingID
    }

    public var isPaired: Bool { macName != nil }

    public func isPaused(at now: Date = Date()) -> Bool {
        status?.pausedUntil.map { $0 > now } ?? false
    }

    /// 連著時，Mac 只在狀態改變才推送：坐著工作一兩個小時沒有新消息是正常的，不能標成舊的。
    /// 也不能永遠不標：App 被滑掉、Mac 直接關機時，沒有人會來把 `connected` 改成 false。
    public static let connectedStaleAfter: TimeInterval = 3 * 3600

    /// 小工具上要不要提醒「這是舊的狀態」。
    public func isStale(at now: Date = Date()) -> Bool {
        !connected || now.timeIntervalSince(updatedAt) >= Self.connectedStaleAfter
    }

    /// 只比較小工具會顯示的內容，用來決定要不要寫進鑰匙圈。要不要請系統重畫由 `WidgetRefresh` 決定（重畫次數有限額）。
    public var widgetSignature: String {
        guard let status else { return "\(macName ?? "-")|\(connected)" }
        return "\(macName ?? "-")|\(connected)|\(status.presence.rawValue)|\(status.locked)|\(status.pausedUntil?.timeIntervalSince1970 ?? 0)"
    }
}

// MARK: - 要存什麼、要顯示什麼

extension SharedStatus {
    /// 這份存檔是不是目前配對的那台 Mac。只比名稱不夠：換配對到同名的 Mac 會混在一起；
    /// 舊版存的沒有配對編號，才退回比名稱。
    public func belongs(to pairing: PairingInfo) -> Bool {
        if let pairingID { return pairingID == pairing.id }
        return macName == pairing.macName
    }

    /// App 要存給小工具的內容。
    ///
    /// 剛打開 App、還沒連上 Mac 時，手上沒有狀態（`live` 是 nil）。這時沿用上次存的，只把「連著」改成 false：
    /// 以前直接存成空白，系統在背景為藍牙叫醒 App 一次，小工具就變成「還沒連上 Mac」。取消配對才清空。
    /// `saved` 是上次存的那份（換配對後不用另外清，配對對不上就不會用）。
    public static func toStore(live: LinkStatus?, liveUpdatedAt: Date?, connected: Bool, saved: SharedStatus?,
                               pairing: PairingInfo?, now: Date) -> SharedStatus {
        guard let pairing else { return SharedStatus(macName: nil, status: nil, connected: false, updatedAt: now) }
        // Mac 離開前的那則告別是精簡過的（沒有電量、裝置名稱），不要蓋掉完整的那份
        if let live, live.farewell == nil {
            return SharedStatus(macName: pairing.macName, status: live.withoutOneShots, connected: connected,
                                updatedAt: liveUpdatedAt ?? now, pairingID: pairing.id)
        }
        guard let saved, saved.belongs(to: pairing), let status = saved.status else {
            return SharedStatus(macName: pairing.macName, status: nil, connected: false, updatedAt: now, pairingID: pairing.id)
        }
        return SharedStatus(macName: pairing.macName, status: status, connected: false,
                            updatedAt: saved.updatedAt, pairingID: pairing.id)
    }

    /// 畫面要顯示的狀態。
    public struct Shown: Sendable, Equatable {
        public var status: LinkStatus?
        public var updatedAt: Date?
        /// 是上次存的，不是這次連線收到的：只能拿來顯示，能不能翻頁、打字一律看 `LinkCentral.status`。
        public var isSaved: Bool

        public init(status: LinkStatus?, updatedAt: Date?, isSaved: Bool) {
            self.status = status
            self.updatedAt = updatedAt
            self.isSaved = isSaved
        }
    }

    /// 這次還沒收到 Mac 的狀態時，先顯示上次存的，打開 App 第一格就有內容。
    /// 換過配對、取消配對後，舊的那台不會再出現。
    public static func toShow(live: LinkStatus?, liveUpdatedAt: Date?, saved: SharedStatus?,
                              pairing: PairingInfo?, now: Date) -> Shown {
        guard let pairing else { return Shown(status: nil, updatedAt: nil, isSaved: false) }
        if let live { return Shown(status: live, updatedAt: liveUpdatedAt, isSaved: false) }
        guard let saved, saved.belongs(to: pairing), var status = saved.at(now).status else {
            return Shown(status: nil, updatedAt: nil, isSaved: false)
        }
        // 「今天在座」是存的那一天的，隔天再拿出來就是錯的
        if !Calendar.current.isDate(saved.updatedAt, inSameDayAs: now) { status.mac?.deskSecondsToday = nil }
        // 暫停在這之間到期：我們最後確定的事是「到點就結束」，時間要跟著寫那一刻
        let ended = saved.status?.pausedUntil.flatMap { $0 <= now ? $0 : nil }
        return Shown(status: status, updatedAt: max(saved.updatedAt, ended ?? saved.updatedAt), isSaved: true)
    }
}

extension LinkStatus {
    /// 只對當下有意義的欄位（事件、提醒、解鎖前的挑戰、回覆哪個指令）不要存起來，下次打開 App 不會又被當成剛發生。
    var withoutOneShots: LinkStatus {
        var copy = self
        copy.event = nil
        copy.eventAt = nil
        copy.notice = nil
        copy.challenge = nil
        copy.replyTo = nil
        copy.refusal = nil
        return copy
    }

    /// 暫停到點之後的樣子。Mac 沒有新消息，所以不知道人在不在，只知道暫停結束了；簡報的暫停到期也等於簡報結束。
    var afterPause: LinkStatus {
        var copy = self
        copy.pausedUntil = nil
        if copy.presence == .paused {
            copy.presence = .waiting
            copy.detail = StatusDetail(kind: .pauseEnded)
            copy.summary = copy.displaySummary
        }
        if copy.presenter == .presenting {
            copy.presenter = .enabled
            copy.presentationStartedAt = nil
            copy.presentationMinutes = nil
        }
        return copy
    }
}

// MARK: - 小工具的時間軸

extension SharedStatus {
    /// 時間軸上的一格：從 `date` 開始顯示 `shared`。
    public struct Moment: Sendable, Equatable {
        public let date: Date
        public let shared: SharedStatus
    }

    /// 到了 `date` 那一刻該顯示的內容：暫停已經到點的話，換成恢復後的樣子。
    public func at(_ date: Date) -> SharedStatus {
        guard let status, let until = status.pausedUntil, until <= date else { return self }
        var copy = self
        copy.status = status.afterPause
        return copy
    }

    /// 小工具一次交給系統的幾格：現在、暫停到點、變成舊資料。同一份時間軸多放幾格不多花重畫的額度，
    /// 而且準時：不用等 App 被叫醒，也不用每半小時重畫一次碰運氣。
    public func timeline(from now: Date) -> [Moment] {
        var dates = [now]
        if let until = status?.pausedUntil, until > now { dates.append(until) }
        let stale = updatedAt.addingTimeInterval(Self.connectedStaleAfter)
        if connected, stale > now { dates.append(stale) }
        return dates.sorted().map { Moment(date: $0, shared: at($0)) }
    }

    /// 時間軸用完後隔多久再請系統來拿一次。狀態變了 App 會主動要求重畫，這只是保險。
    public static let timelineReload: TimeInterval = 6 * 3600

    /// 小工具最下面那行小字；一切正常時是 nil，不用寫時間。
    public func timeNote(at date: Date) -> String? {
        guard let status else { return nil }
        if isStale(at: date) {
            return String(localized: "\(StatusClock.text(updatedAt, now: date)) 時的狀態", bundle: .module)
        }
        if status.locked {
            return status.mac?.lastLockedAt.map { String(localized: "\(StatusClock.text($0, now: date)) 鎖定", bundle: .module) }
        }
        guard isPaused(at: date), let until = status.pausedUntil else { return nil }
        return String(localized: "暫停到 \(StatusClock.text(until, now: date))", bundle: .module)
    }
}

/// 存在共用的鑰匙圈群組：App 與小工具的 `keychain-access-groups` 都列了它。
///
/// 不用 App Group，因為建立 App Group 要登入開發者網站；萬用與正式的描述檔本來就允許
/// 同一個團隊前綴下的任何鑰匙圈群組。群組全名（含團隊前綴）由 Info.plist 的
/// `PresenceSharedKeychainGroup` 提供。iPhone 與手錶各自是不同的鑰匙圈。
public enum SharedStatusStore {
    private static let service = "com.chung.presence.remote.shared"
    private static let account = "status"

    private static var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let group = Bundle.main.object(forInfoDictionaryKey: "PresenceSharedKeychainGroup") as? String, !group.isEmpty {
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    public static func load() -> SharedStatus? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? WatchMessage.decode(SharedStatus.self, from: data)
    }

    /// 上次寫進鑰匙圈的內容與時間。內容沒變就不用每則狀態都讀一次、寫一次鑰匙圈。
    private static let gate = Mutex(SaveGate())

    /// 回傳 true 表示小工具顯示的內容變了。
    @discardableResult
    public static func save(_ shared: SharedStatus) -> Bool {
        let now = Date()
        let (needed, lastSignature) = gate.withLock { ($0.needsWrite(shared, at: now), $0.signature) }
        guard needed else { return false }
        let changed = (lastSignature ?? load()?.widgetSignature) != shared.widgetSignature
        guard let data = try? WatchMessage.encode(shared) else { return changed }
        let update: [String: Any] = [kSecValueData as String: data]
        var result = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            var item = baseQuery
            item[kSecValueData as String] = data
            // 鎖定畫面的小工具要在手機鎖著時也讀得到
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            result = SecItemAdd(item as CFDictionary, nil)
        }
        if result == errSecSuccess {
            gate.withLock { $0.wrote(shared, at: now) }
        } else {
            // 沒寫進去就不記，下一則狀態再試
            LinkLog.write("[共用狀態] 寫入失敗（\(result)）")
        }
        return changed
    }
}

/// 要不要寫進鑰匙圈：小工具看得到的內容變了就寫；沒變的話一分鐘最多一次（更新時間、電量這些跟著補上）。
struct SaveGate: Sendable {
    static let interval: TimeInterval = 60

    private var last: (signature: String, pairingID: UUID?, at: Date)?

    var signature: String? { last?.signature }

    func needsWrite(_ shared: SharedStatus, at now: Date) -> Bool {
        guard let last, last.signature == shared.widgetSignature, last.pairingID == shared.pairingID else { return true }
        // 時鐘被往回調時算出來是負的，照樣寫
        return !(0..<Self.interval).contains(now.timeIntervalSince(last.at))
    }

    mutating func wrote(_ shared: SharedStatus, at now: Date) {
        last = (shared.widgetSignature, shared.pairingID, now)
    }
}
