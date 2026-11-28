import Foundation

/// 連不上、連上卻沒反應時，等多久換下一招。數字的來由在 `docs/companion-app.md`「連線自己修復」。
public enum LinkRecovery {
    /// 待命連線掛了這麼久還沒連上，就同時搜尋 Mac。正常重連在 1～2 秒內，等太短會白白打斷它。
    public static let pendingBeforeScan: TimeInterval = 3

    /// 搜尋到 Mac 就取消待命連線重連。重連要 1.6～2 秒才建立完成（2026-11-28 實測），
    /// 太快再取消一次會一直打斷它、永遠連不上，所以每取消一次，下一次等久一點：3、7.5、15 秒。
    public static func scanDelay(afterRestarts restarts: Int, base: TimeInterval = pendingBeforeScan) -> TimeInterval {
        let factors: [Double] = [1, 2.5, 5]
        return base * factors[min(max(restarts, 0), factors.count - 1)]
    }
    /// 打招呼這麼久沒回覆就再送一次。正常回覆在 0.2 秒內。
    /// 使用者剛打開 App：待命連線只先等這麼一下就同時搜尋。Mac 的 Presence 重開過之後，記住的那台常常連不上，
    /// 等滿 `pendingBeforeScan` 再搜尋要多花 3 秒（2026-11-28 實測冷啟動 5.1 秒）。只用在這次斷線的第一次嘗試。
    public static let eagerScanDelay: TimeInterval = 0.2

    /// 搜尋這麼久沒找到 Mac 就先停：Mac 不在附近時（筆電留在公司）不能整晚一直搜尋。待命連線還掛著，Mac 回來系統照樣會連。
    public static let scanWindow: TimeInterval = 20

    /// 搜尋落空之後隔多久再搜尋一次：15、30、60、120 秒，最長 5 分鐘。打開 App 或送指令時不等這個，馬上搜尋。
    public static func rescanDelay(afterEmptyScans count: Int) -> TimeInterval {
        min(15 * pow(2, Double(max(count, 1) - 1)), 300)
    }

    public static let helloRetry: TimeInterval = 2
    /// 打招呼總共等這麼久；沒回覆就斷掉重連（沒驗證過的那台則換下一台）。
    public static let helloTimeout: TimeInterval = 5
    /// 藍牙連上後，查服務、訂閱、打招呼全部要在這麼久內完成，不然斷掉重連。要比 `helloTimeout` 長。
    public static let prepareTimeout: TimeInterval = 10
}
