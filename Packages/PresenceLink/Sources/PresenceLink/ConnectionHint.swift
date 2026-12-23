import SwiftUI

/// 連不上 Mac 時，狀態卡換成的樣子：一個圖示、一句原因、一句該怎麼做、最多一顆按鈕。
///
/// 只有確定時才說具體的原因，其他一律「找不到 Mac」：說錯原因，人會去修沒有壞的東西。
public struct ConnectionHint: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// `LinkCentral` 忘掉記住的那台、重新搜尋，配對不動。
        case reconnect
        /// 這個 App 在系統設定裡的那一頁（只有沒給權限時有用；藍牙關著時系統不讓 App 帶過去）。
        case openSettings
        /// 重新掃描 Mac 上的 QR code。
        case rescan

        public var title: String {
            switch self {
            case .reconnect: String(localized: "重新連線", bundle: .module)
            case .openSettings: String(localized: "打開設定", bundle: .module)
            case .rescan: String(localized: "重新掃描", bundle: .module)
            }
        }
    }

    public let symbol: String
    public let title: String
    public let detail: String
    /// nil 是沒有按鈕：要做的事不在這個 App 裡。
    public let action: Action?
    /// 要使用者動手才會好；false 是等一下可能自己連上，圖示用灰色就好。
    public let needsAttention: Bool

    public var tint: Color { needsAttention ? Palette.warn : .secondary }

    /// 斷線這麼久才換成這個樣子。在這之前多半會自己連回來，狀態卡用 `StatusFreshness` 變灰就夠了。
    public static let delay: TimeInterval = 10

    /// 不用說明時是 nil。
    /// - Parameter lostFor: 連不上幾秒了（從 `LinkCentral.lostAt` 算到現在）；連著或不知道是 nil。
    public static func make(state: LinkCentral.State, problem: LinkProblem?, lostFor: TimeInterval?) -> ConnectionHint? {
        switch state {
        case .connected, .notPaired:
            return nil
        case .bluetoothOff:
            return ConnectionHint(symbol: "antenna.radiowaves.left.and.right.slash",
                                  title: String(localized: "藍牙沒有開啟", bundle: .module),
                                  detail: String(localized: "從控制中心打開藍牙", bundle: .module),
                                  action: nil, needsAttention: true)
        case .unauthorized:
            return ConnectionHint(symbol: "hand.raised.fill",
                                  title: String(localized: "沒有藍牙權限", bundle: .module),
                                  detail: String(localized: "到設定裡允許使用藍牙", bundle: .module),
                                  action: .openSettings, needsAttention: true)
        case .idle, .searching, .connecting:
            break
        }
        switch problem {
        case .unpairedByMac:
            return ConnectionHint(symbol: "qrcode.viewfinder",
                                  title: String(localized: "Mac 已經解除配對", bundle: .module),
                                  detail: String(localized: "要繼續用，請重新掃描 Mac 上的 QR code", bundle: .module),
                                  action: .rescan, needsAttention: true)
        case .notRecognized:
            return ConnectionHint(symbol: "qrcode.viewfinder",
                                  title: String(localized: "Mac 不認得這支 iPhone", bundle: .module),
                                  detail: String(localized: "請重新掃描 Mac 上的 QR code", bundle: .module),
                                  action: .rescan, needsAttention: true)
        case .presenceNotRunning:
            return ConnectionHint(symbol: "laptopcomputer.slash",
                                  title: String(localized: "Mac 上的 Presence 沒有打開", bundle: .module),
                                  detail: String(localized: "在 Mac 上打開 Presence 就會連上", bundle: .module),
                                  action: .reconnect, needsAttention: true)
        case .clockSkew:
            return ConnectionHint(symbol: "clock.badge.exclamationmark",
                                  title: String(localized: "Mac 和 iPhone 的時間差太多", bundle: .module),
                                  detail: String(localized: "請把兩邊的時間都設成自動", bundle: .module),
                                  action: .reconnect, needsAttention: true)
        case .macNotFound, nil:
            guard let lostFor, lostFor >= delay else { return nil }
            return ConnectionHint(symbol: "antenna.radiowaves.left.and.right.slash",
                                  title: String(localized: "找不到 Mac", bundle: .module),
                                  detail: String(localized: "請確認 Mac 開著、就在附近", bundle: .module),
                                  action: .reconnect, needsAttention: false)
        }
    }
}
