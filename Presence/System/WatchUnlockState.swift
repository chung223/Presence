import Foundation
import SystemConfiguration

/// macOS 內建「用 Apple Watch 解鎖」的狀態：有沒有開、是不是正在進行。
///
/// 系統把這兩件事公開在動態儲存區，以使用者編號為鍵（`{501: 1}`），不用任何權限，讀一次約 0.03 毫秒
/// （2026-12-22 在 macOS 27.2 實測）。這不是正式文件寫明的介面，讀不到就回 nil，呼叫端照「不知道」處理。
nonisolated enum WatchUnlockState {
    /// 系統設定裡有沒有打開。
    static var isEnabled: Bool? { flag("Enabled") }
    /// 正在跟手錶確認。這段時間密碼欄是藏起來的，打字會落空。
    static var isInProgress: Bool? { flag("InProgress") }

    private static func flag(_ name: String) -> Bool? {
        if Demo.isActive { return nil }
        guard let store = SCDynamicStoreCreate(nil, "Presence" as CFString, nil, nil),
              let value = SCDynamicStoreCopyValue(store, "com.apple.sharing:/AutoUnlock/\(name)" as CFString) as? [AnyHashable: Any]
        else { return nil }
        // 鍵是使用者編號；橋接後可能是字串或數字，兩種都接受
        let uid = getuid()
        let entry = value[String(uid)] ?? value[NSNumber(value: uid)]
        return (entry as? NSNumber)?.boolValue
    }
}
