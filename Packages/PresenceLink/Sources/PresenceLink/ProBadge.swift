import Foundation

extension ProAccess {
    /// 功能卡片上要不要放「PRO」標記。
    ///
    /// 剛打開 App 時購買紀錄還沒讀完，先照上次讀到的：買過的人不會每次都看到標記閃一下。
    /// 連上次的都沒有（第一次打開、剛更新到這版）就先不放，讀完再出現。
    /// 只管標記。能不能用還是要等讀完再判斷。
    /// - Parameter lastKnownPro: 上次讀完時有沒有 Pro（App 存在 UserDefaults）；沒存過是 nil，不要當成 false。
    public static func showsBadge(loaded: Bool, isPro: Bool, lastKnownPro: Bool?) -> Bool {
        loaded ? !isPro : lastKnownPro == false
    }
}
