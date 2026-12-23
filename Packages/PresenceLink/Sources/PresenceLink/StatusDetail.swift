import Foundation

/// Mac 狀態的結構化內容，讓 iPhone、手錶、小工具用自己的語言組出那一行狀態。
/// `LinkStatus.summary` 是 Mac 用 Mac 的語言組好的文字：手機換成別的語言時會對不上（2026-10-16 使用者發現）。
/// 種類存成字串：新版 Mac 多了種類時，舊版 iPhone 認不得就退回 `summary`。
public struct StatusDetail: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case needsDevice, bluetoothOff, paused, presenting, suspended, lockPending, lockPendingActive
        case waiting, near, leaving, awayWeak, awayLost
        /// Mac 不會送這個：手上的狀態寫著「暫停到 3 點」，過了 3 點卻還沒有新消息時，手機自己換上（`LinkStatus.afterPause`）。
        case pauseEnded
    }

    /// 依情境暫停的原因（對應 PresenceCore 的 `ContextRules.Suspension`）。
    public enum Suspension: Codable, Sendable, Equatable {
        case presenting(app: String)
        case trustedNetwork(name: String)
        case onACPower
        case outsideSchedule
    }

    public var kind: String
    /// 在附近時是在附近的裝置；其他狀態只監控一台時是那一台，空的表示「所有裝置」。
    public var devices: [String]
    public var rssi: Int?
    /// 離開中：還有幾秒鎖定。
    public var leavingSeconds: Int?
    public var suspension: Suspension?
    /// 依情境暫停時，自動解鎖也一起暫停。
    public var suspendsUnlock: Bool?

    public init(kind: Kind, devices: [String] = [], rssi: Int? = nil, leavingSeconds: Int? = nil,
                suspension: Suspension? = nil, suspendsUnlock: Bool? = nil) {
        self.kind = kind.rawValue
        self.devices = devices
        self.rssi = rssi
        self.leavingSeconds = leavingSeconds
        self.suspension = suspension
        self.suspendsUnlock = suspendsUnlock
    }

    /// 和 Mac 選單列的狀態同一套句子（字串鍵與翻譯跟 Mac 版相同）；認不得的種類回傳 nil。
    public var localizedSummary: String? {
        guard let kind = Kind(rawValue: kind) else { return nil }
        let subject = devices.isEmpty ? String(localized: "所有裝置", bundle: .module) : ListFormatter.localizedString(byJoining: devices)
        let rssi = rssi.map { " · \($0) dBm" } ?? ""
        let title: String
        switch kind {
        case .needsDevice: return String(localized: "還沒選擇裝置", bundle: .module)
        case .bluetoothOff: return String(localized: "藍牙無法使用", bundle: .module)
        case .pauseEnded: return String(localized: "暫停已結束", bundle: .module)
        case .suspended:
            let reason = switch suspension {
            case .presenting(let app): String(localized: "「\(app)」正在播放簡報", bundle: .module)
            case .trustedNetwork(let name): String(localized: "在「\(name)」", bundle: .module)
            case .onACPower: String(localized: "接著電源", bundle: .module)
            case .outsideSchedule, nil: String(localized: "不在設定的時段", bundle: .module)
            }
            return suspendsUnlock == true
                ? String(localized: "\(reason)，暫停自動鎖定與解鎖", bundle: .module)
                : String(localized: "\(reason)，暫停自動鎖定", bundle: .module)
        case .near: return String(localized: "\(subject) 在附近\(rssi)", bundle: .module)
        case .paused: title = String(localized: "已暫停", bundle: .module)
        case .presenting: title = String(localized: "簡報中", bundle: .module)
        case .lockPending: title = String(localized: "即將鎖定", bundle: .module)
        case .lockPendingActive: title = String(localized: "偵測到你還在操作，暫緩鎖定", bundle: .module)
        case .waiting: title = String(localized: "等待訊號", bundle: .module)
        case .leaving: title = String(localized: "離開中，\(leavingSeconds ?? 0) 秒後鎖定", bundle: .module)
        case .awayWeak: title = String(localized: "不在附近", bundle: .module)
        case .awayLost: title = String(localized: "收不到訊號", bundle: .module)
        }
        return String(localized: "\(subject)：\(title)\(rssi)", bundle: .module)
    }
}

extension LinkStatus {
    /// 要顯示的那一行狀態：Mac 有送結構化內容就用這台裝置的語言組，否則用 Mac 組好的文字。
    public var displaySummary: String {
        detail?.localizedSummary ?? summary
    }

    /// 同一行狀態，但不帶訊號強度（「 · -52 dBm」）：給主畫面這種只要知道「在不在」的地方。
    public var displayHeadline: String {
        if var detail, detail.rssi != nil {
            detail.rssi = nil
            if let text = detail.localizedSummary { return text }
        }
        return displaySummary.replacing(/\ · -?\d+ dBm/, with: "")
    }
}

extension LinkStatus {
    /// 幾個字就講完的狀態，給最小的小工具這種放不下整句的地方。
    public var shortHeadline: String {
        if locked { return String(localized: "已鎖定", bundle: .module) }
        if presenter == .presenting { return String(localized: "簡報中", bundle: .module) }
        if detail?.kind == StatusDetail.Kind.pauseEnded.rawValue { return String(localized: "暫停已結束", bundle: .module) }
        return switch presence {
        case .near: String(localized: "在附近", bundle: .module)
        case .leaving: String(localized: "離開中", bundle: .module)
        case .away: String(localized: "不在附近", bundle: .module)
        case .waiting: String(localized: "等待訊號", bundle: .module)
        case .paused, .suspended: String(localized: "已暫停", bundle: .module)
        case .lockPending: String(localized: "即將鎖定", bundle: .module)
        case .noDevice: String(localized: "還沒選擇裝置", bundle: .module)
        case .bluetoothOff: String(localized: "藍牙無法使用", bundle: .module)
        }
    }

    /// 斷線後放在小字的那一行：「上午10:41 時：Apple Watch 在附近」。帶著時間，才不會被當成現在的狀態。
    public func lastKnownText(at date: Date, now: Date = Date()) -> String {
        let headline = locked ? String(localized: "已鎖定", bundle: .module) : displayHeadline
        return String(localized: "\(StatusClock.text(date, now: now)) 時：\(headline)", bundle: .module)
    }
}

/// 狀態的時間一律寫固定時刻（「上午10:41」），不寫「7 秒前」：每秒在跳的字會一直把視線拉過去。
public enum StatusClock {
    /// 不是今天的就加上日期，免得把昨天的當成今天的。
    public static func text(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month().day().hour().minute())
    }
}
