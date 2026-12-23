import Foundation

/// Mac（藍牙週邊）與 iPhone、Apple Watch（中央端）之間的協定。
///
/// - iPhone／手錶寫入「指令」特徵：`RequestFrame`（配對編號＋加密的 `LinkRequest`）。
/// - Mac 用「狀態」特徵通知：加密的 `LinkStatus`，太長就用 `LinkChunker` 切段。
/// - 每個配對有自己的 256 位元金鑰；Mac 依連線記住對方的配對，用對應的金鑰加密狀態。
public enum LinkIdentifiers {
    public static let service = "5B1D1001-6A1F-4C7E-9E43-2F0B7C1A8D10"
    public static let command = "5B1D1002-6A1F-4C7E-9E43-2F0B7C1A8D10"
    public static let status = "5B1D1003-6A1F-4C7E-9E43-2F0B7C1A8D10"
    /// 雷射筆、聚光燈的連續位置（`PointerFrame`，寫入不等回覆）。舊版 Mac 沒有這個特徵。
    public static let pointer = "5B1D1004-6A1F-4C7E-9E43-2F0B7C1A8D10"
    /// 觸控板與鍵盤的事件（`InputFrame`，寫入不等回覆）。舊版 Mac 沒有這個特徵。
    public static let input = "5B1D1005-6A1F-4C7E-9E43-2F0B7C1A8D10"
}

public enum LinkCommand: Codable, Sendable, Equatable {
    /// 連上後先打招呼，讓 Mac 知道這條連線屬於哪個配對、裝置叫什麼。
    case hello(deviceName: String)
    case status
    case lock
    case pause(minutes: Int)
    case resume
    /// 回應 Mac 的在場確認：原樣送回 `LinkStatus.challenge`。指令本身用配對金鑰加密，
    /// Mac 收到就知道是配對過的裝置、而且此刻真的連著。
    /// `rssi`：iPhone 自己量到的 Mac 訊號（選填；量不到、手錶、舊版 iPhone 都是 nil）。
    /// 目前只寫進 Mac 的解鎖紀錄，不影響要不要解鎖。
    case confirm(challenge: Data, rssi: Int? = nil)
    /// 簡報遙控：翻頁、開始與結束播放、黑畫面。Mac 要先在「iPhone 遙控」允許。
    case presenter(PresenterAction)
    /// 開始或結束簡報：簡報時 Mac 暫停自動鎖定，拿著手機走到台前也不會鎖。
    case presentation(active: Bool)
    /// 跳到第幾頁：Mac 輸入頁碼再按 Return（Keynote、PowerPoint、Google 簡報都支援）。
    case goToSlide(Int)
    /// 簡報計時：從什麼時候開始算、預定講幾分鐘（nil 表示不限）。存在 Mac 上，手機、手錶、鎖定畫面顯示同一個倒數。
    case presentationTimer(startedAt: Date, minutes: Int?)
    /// 調 Mac 的系統音量（簡報裡的影片太大聲或太小聲時）。Mac 直接調目前的聲音輸出，不模擬音量鍵，
    /// 投影畫面上不會跳出音量圖示。手機看 `LinkStatus.volume` 有沒有值決定要不要顯示，舊版 Mac 收不到。
    case volume(VolumeChange)
    /// 打開或關掉觸控板與鍵盤畫面：Mac 調低藍牙延遲、遠端操作時不自動鎖定；關掉時放開所有按住的鍵。
    /// 手機看 `LinkStatus.remoteInput` 有沒有值決定要不要送，舊版 Mac 收不到。
    case remoteInput(active: Bool)
}

extension LinkCommand {
    /// 要 Presence Pro 才能送的指令。結束簡報、關掉觸控板不算：沒有 Pro 也要能讓 Mac 恢復自動鎖定。
    public var needsPro: Bool {
        switch self {
        case .presenter, .goToSlide, .presentationTimer, .presentation(active: true), .volume, .remoteInput(active: true): true
        case .hello, .status, .lock, .pause, .resume, .confirm, .presentation(active: false), .remoteInput(active: false): false
        }
    }
}

/// 簡報遙控能按的鍵。只有這幾個，Mac 不接受任意按鍵。
public enum PresenterAction: String, Codable, Sendable, CaseIterable {
    case next, previous
    /// 開始播放：Mac 依前景的 App 送對應的快捷鍵。
    case start
    /// 結束播放（Esc）。
    case end
    /// 把投影畫面變黑（B），再按一次回來。
    case blank
}

/// 音量要怎麼調。
public enum VolumeChange: Codable, Sendable, Equatable {
    /// 調到 0～1。
    case set(Double)
    /// 大聲或小聲一格，跟 Mac 鍵盤的音量鍵一樣（一格 1/16）。
    case step(up: Bool)
    case mute(Bool)
}

/// Mac 目前的音量。
public struct MacVolume: Codable, Sendable, Equatable {
    /// 0～1。
    public var level: Double
    public var muted: Bool
    /// 目前的聲音輸出能不能從 Mac 調音量：接 HDMI 的電視、投影機常常不行（Mac 鍵盤的音量鍵也沒用）。
    public var adjustable: Bool

    public init(level: Double, muted: Bool, adjustable: Bool) {
        self.level = min(max(level, 0), 1)
        self.muted = muted
        self.adjustable = adjustable
    }
}

/// Mac 沒有執行指令的原因，iPhone 與手錶依此顯示自己語言的說明。
public enum CommandRefusal: String, Codable, Sendable {
    /// Mac 上沒有允許簡報遙控。
    case presenterNotAllowed
    /// Mac 沒有輔助使用權限，不能送按鍵。
    case noAccessibility
    /// Mac 螢幕鎖著：不送按鍵，免得打進登入畫面。
    case screenLocked
    /// 沒有 Presence Pro（iPhone 代手錶轉送簡報指令時判斷，不是 Mac 回的）。
    case proRequired
    /// Mac 目前的聲音輸出不能調音量（例如接 HDMI 的電視）。
    case volumeNotAdjustable

    public var message: String {
        switch self {
        case .presenterNotAllowed:
            String(localized: "請在 Mac 的 Presence 打開「iPhone 遙控 › 允許簡報遙控」", bundle: .module)
        case .noAccessibility:
            String(localized: "Mac 上的 Presence 沒有輔助使用權限，不能翻頁", bundle: .module)
        case .screenLocked:
            String(localized: "Mac 螢幕鎖著，先解鎖才能翻頁", bundle: .module)
        case .proRequired:
            String(localized: "需要 Presence Pro，請在 iPhone 升級", bundle: .module)
        case .volumeNotAdjustable:
            String(localized: "這個聲音輸出不能從 Mac 調，請用電視或投影機的遙控器", bundle: .module)
        }
    }
}

extension LinkStatus {
    /// 預定的結束時間；沒設演講長度是 nil。
    public var presentationEndsAt: Date? {
        guard let start = presentationStartedAt, let minutes = presentationMinutes else { return nil }
        return start.addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// 回覆的指令沒有做成的原因；Mac 用了這版不認得的原因時，給一般的說明。
    public var refusalMessage: String? {
        guard let refusal else { return nil }
        return CommandRefusal(rawValue: refusal)?.message ?? String(localized: "Mac 沒有接受這個指令", bundle: .module)
    }
}

/// Mac 對簡報遙控的支援。`LinkStatus.presenter` 是 nil 表示 Mac 上的 Presence 太舊、看不懂簡報指令。
public enum PresenterSupport: String, Codable, Sendable {
    /// Mac 上沒有允許簡報遙控。
    case disabled
    case enabled
    /// 正在簡報：已暫停自動鎖定。
    case presenting
}

public struct LinkRequest: Codable, Sendable, Equatable {
    public let id: UUID
    public let sentAt: Date
    public let command: LinkCommand

    public init(_ command: LinkCommand, id: UUID = UUID(), sentAt: Date = Date()) {
        self.id = id
        self.sentAt = sentAt
        self.command = command
    }
}

public enum MacPresence: String, Codable, Sendable {
    case near, leaving, away, waiting, paused, suspended, lockPending, noDevice, bluetoothOff
}

public enum LinkEvent: String, Codable, Sendable {
    /// 裝置離開，Mac 自動鎖定
    case lockedAway
    /// 從選單、快捷鍵、iPhone 或手錶手動鎖定
    case lockedManually
    case unlocked
    /// 裝置不在附近時被手動解鎖
    case unlockedWhileAway
}

/// 配對的 Mac 的基本資訊，給手機主畫面看。每一項都可能沒有（桌機沒有電池、還沒鎖過）。
/// 只在回覆與狀態真的改變時一起送，不會為了電量或在座時間變了就另外推送。
public struct MacInfo: Codable, Sendable, Equatable {
    /// 電量 0～100；沒有電池的 Mac 是 nil。
    public var battery: Int?
    public var charging: Bool?
    /// 今天坐在電腦前多久（秒）。
    public var deskSecondsToday: Int?
    public var lastLockedAt: Date?
    public var lastUnlockedAt: Date?

    public init(battery: Int? = nil, charging: Bool? = nil, deskSecondsToday: Int? = nil,
                lastLockedAt: Date? = nil, lastUnlockedAt: Date? = nil) {
        self.battery = battery
        self.charging = charging
        self.deskSecondsToday = deskSecondsToday
        self.lastLockedAt = lastLockedAt
        self.lastUnlockedAt = lastUnlockedAt
    }

    public var isEmpty: Bool {
        battery == nil && deskSecondsToday == nil && lastLockedAt == nil && lastUnlockedAt == nil
    }
}

/// Mac 主動告知連線要結束的原因（`LinkStatus.farewell`）。
public enum LinkFarewell: String, Sendable {
    /// Mac 上按了「解除配對」：手機不要再重連，請使用者重新掃描。
    case unpaired
    /// Presence 正在結束或重開（更新、登出）：很可能馬上回來，手機留著重連。
    case restarting
}

/// 要提醒使用者的事（`LinkStatus.notice`）。
public enum LinkNotice: String, Sendable {
    /// 送出鎖定但 Mac 沒有真的鎖上。
    case lockFailed
    /// 手動暫停中，人離開了、Mac 還開著。
    case pausedAway
}

extension LinkStatus {
    public var farewellReason: LinkFarewell? { farewell.flatMap(LinkFarewell.init(rawValue:)) }
    public var noticeKind: LinkNotice? { notice.flatMap(LinkNotice.init(rawValue:)) }
}

/// 連不上 Mac 的原因。只在確定時才設具體的值，其他一律 `.macNotFound`。
public enum LinkProblem: String, Sendable, Equatable {
    /// 找了一陣子都找不到。
    case macNotFound
    /// 連得到 Mac，但上面的 Presence 沒有開。
    case presenceNotRunning
    /// Mac 說不認得這支手機（連續被退回）。
    case notRecognized
    /// Mac 上按了解除配對。
    case unpairedByMac
    /// 手機與 Mac 的時間差太多。
    case clockSkew
}

public struct LinkStatus: Codable, Sendable, Equatable {
    public var macName: String
    public var presence: MacPresence
    /// Mac 上顯示的一行狀態，例如「Weichung 在附近 · -52 dBm」（Mac 的語言）。顯示時用 `displaySummary`。
    public var summary: String
    /// 同一行狀態的結構化內容，手機與手錶用自己的語言組；舊版 Mac 不會送，是 nil。
    public var detail: StatusDetail?
    public var locked: Bool
    public var pausedUntil: Date?
    /// 這次通知要提醒的事件；一般狀態更新是 nil。
    public var event: LinkEvent?
    /// 回覆哪一個指令；主動推送是 nil。
    public var replyTo: UUID?
    /// Mac 要解鎖前的在場確認：收到就馬上用 `LinkCommand.confirm` 送回。
    public var challenge: Data?
    /// 簡報遙控的狀態；舊版 Mac 不會送，是 nil。
    public var presenter: PresenterSupport?
    /// 允許簡報遙控時：Mac 最前面的 App（按鍵會送到這裡），以及它是不是能播放簡報的 App。
    public var frontApp: String?
    public var frontAppPresents: Bool?
    /// 簡報計時（見 `LinkCommand.presentationTimer`）。
    public var presentationStartedAt: Date?
    public var presentationMinutes: Int?
    /// Mac 會畫雷射筆與聚光燈（允許簡報遙控、而且版本夠新）；舊版 Mac 是 nil。
    public var pointer: Bool?
    /// 要畫雷射筆的那個螢幕的寬高比，手機上的觸控區照這個比例。
    public var screenAspect: Double?
    /// Mac 會畫螢光筆（`PointerUpdate.Mode.highlighter`）；舊版 Mac 是 nil，手機就不顯示螢光筆。
    public var highlighter: Bool?
    /// Mac 目前的音量（允許簡報遙控、而且版本夠新）；舊版 Mac 是 nil。
    public var volume: MacVolume?
    /// 能不能用手機當觸控板與鍵盤（`RemoteInputSupport` 的 rawValue）；舊版 Mac 是 nil。用 `remoteInputSupport` 讀。
    public var remoteInput: String?
    /// 回覆的指令沒有做成時的原因（`CommandRefusal` 的 rawValue）。存成字串：新版 Mac 多了原因，
    /// 舊版 iPhone 也還解得開整則狀態。
    public var refusal: String?
    /// Mac 的基本資訊；舊版 Mac 不會送，是 nil。
    public var mac: MacInfo?
    /// Mac 要離開了（`LinkFarewell` 的 rawValue）：解除配對，或 Presence 正在重開。存成字串，舊版 iPhone 會略過。用 `farewellReason` 讀。
    public var farewell: String?
    /// 要提醒使用者的事（`LinkNotice` 的 rawValue），不是 `LinkEvent`：那是列舉，加新值會讓舊版 iPhone 整則狀態解不開。用 `noticeKind` 讀。
    public var notice: String?
    /// `event` 實際發生的時間。只有補送舊事件（人不在時有人解鎖）才有值；nil 表示就是現在。
    public var eventAt: Date?
    public var sentAt: Date

    public init(macName: String, presence: MacPresence, summary: String, detail: StatusDetail? = nil, locked: Bool,
                pausedUntil: Date? = nil, event: LinkEvent? = nil, replyTo: UUID? = nil,
                challenge: Data? = nil, presenter: PresenterSupport? = nil, refusal: String? = nil,
                frontApp: String? = nil, frontAppPresents: Bool? = nil,
                presentationStartedAt: Date? = nil, presentationMinutes: Int? = nil,
                pointer: Bool? = nil, screenAspect: Double? = nil, highlighter: Bool? = nil, volume: MacVolume? = nil,
                remoteInput: String? = nil, sentAt: Date = Date()) {
        self.macName = macName
        self.presence = presence
        self.summary = summary
        self.detail = detail
        self.locked = locked
        self.pausedUntil = pausedUntil
        self.event = event
        self.replyTo = replyTo
        self.challenge = challenge
        self.presenter = presenter
        self.refusal = refusal
        self.frontApp = frontApp
        self.frontAppPresents = frontAppPresents
        self.presentationStartedAt = presentationStartedAt
        self.presentationMinutes = presentationMinutes
        self.pointer = pointer
        self.screenAspect = screenAspect
        self.highlighter = highlighter
        self.volume = volume
        self.remoteInput = remoteInput
        self.sentAt = sentAt
    }
}
