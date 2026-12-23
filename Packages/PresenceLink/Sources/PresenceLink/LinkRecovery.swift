import CoreBluetooth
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

    /// 使用者剛打開 App：待命連線只先等這麼一下就同時搜尋。Mac 的 Presence 重開過之後，記住的那台常常連不上，
    /// 等滿 `pendingBeforeScan` 再搜尋要多花 3 秒（2026-11-28 實測冷啟動 5.1 秒）。只用在這次斷線的第一次嘗試。
    public static let eagerScanDelay: TimeInterval = 0.2

    /// 搜尋這麼久沒找到 Mac 就先停：Mac 不在附近時（筆電留在公司）不能整晚一直搜尋。待命連線還掛著，Mac 回來系統照樣會連。
    public static let scanWindow: TimeInterval = 20

    /// 搜尋落空之後隔多久再搜尋一次：15、30、60、120 秒，最長 5 分鐘。打開 App 或送指令時不等這個，馬上搜尋。
    public static func rescanDelay(afterEmptyScans count: Int) -> TimeInterval {
        min(15 * pow(2, Double(max(count, 1) - 1)), 300)
    }

    /// 打招呼這麼久沒回覆就再送一次。正常回覆在 0.2 秒內。
    public static let helloRetry: TimeInterval = 2
    /// 打招呼總共等這麼久；沒回覆就斷掉重連（沒驗證過的那台則換下一台）。
    public static let helloTimeout: TimeInterval = 5
    /// 查到服務後，訂閱、打招呼全部要在這麼久內完成（查服務自己也是這個時限），不然斷掉重連。要比 `helloTimeout` 長。
    public static let prepareTimeout: TimeInterval = 10

    /// 計時器到了，搜尋要不要再多留一下。App 在背景被暫停時計時器停住、系統照樣在找；
    /// 找到 Mac 而叫醒 App 時，過期的計時器可能搶先跑，把剛找到的結果丟掉。晚到這麼多就再等 2 秒。
    static func scanGrace(elapsed: TimeInterval) -> TimeInterval? {
        elapsed > scanWindow + 3 ? 2 : nil
    }

    // MARK: - 連得到 Mac，但 Presence 還沒準備好

    /// 查不到 Presence 的服務時不斷線，隔這麼久各再查一次。Mac 上的 Presence 重開、剛睡醒時，
    /// 服務常常只是慢一點；斷線重連要多花 1.6～2.6 秒。
    static let serviceRetryDelays: [TimeInterval] = [0.4, 0.8, 1.6, 3]

    /// 已經重查過 `count` 次，下一次等多久；nil 是不用再查了，Presence 沒有開。
    static func serviceRetryDelay(afterRetries count: Int) -> TimeInterval? {
        serviceRetryDelays.indices.contains(count) ? serviceRetryDelays[count] : nil
    }

    /// Presence 沒有開（或連上了卻一直驗證不完）：隔多久再連一次，5、15、30、60 秒。`count` 從 1 開始。
    static func emptyServiceDelay(_ count: Int) -> TimeInterval {
        let delays: [TimeInterval] = [5, 15, 30, 60]
        return delays[min(max(count, 1), delays.count) - 1]
    }

    // MARK: - 打招呼被退回

    enum HelloRejection: Equatable {
        /// 不是自己的 Mac，換下一台。
        case nextMac
        /// 隔 `helloRejectionRetry` 秒在同一條連線再打一次。
        case retry
        /// 說明原因，隔 `rejectedRetryDelay` 秒再試。
        case slowDown(LinkProblem)
    }

    static let helloRejectionRetry: TimeInterval = 1
    static let rejectedRetryDelay: TimeInterval = 60

    /// `known` 是之前驗證過的那台；`rejections` 是連續被退回幾次（含這次）。
    /// 退回一次不算數：Mac 剛睡醒時可能暫時讀不到鑰匙圈。說錯了會讓人白掃一次配對碼。
    static func helloRejected(known: Bool, rejections: Int, reason: LinkRejection?) -> HelloRejection {
        guard known else { return .nextMac }
        if reason == .clockSkew { return .slowDown(.clockSkew) }
        return rejections < 2 ? .retry : .slowDown(.notRecognized)
    }

    // MARK: - 附近有別人的 Presence

    /// 找到的不是記住的那台：先等這麼久，看自己的 Mac 會不會也出現，再去試它（Mac 的藍牙識別碼偶爾會換）。
    static let strangerPatience: TimeInterval = 2
    /// 被當成「不是自己的 Mac」多久。不能永久：自己的 Mac 換了識別碼、又剛好在忙，也會被當成別人的。
    /// 每被退回一次就加倍（1、2、4 分鐘…最長 1 小時）：同事的 Mac 一直在旁邊的話，每分鐘去連一次很耗電，
    /// 而且 Mac 一次只接受一支手機，會佔到同事的。
    static func rejectionLifetime(times: Int) -> TimeInterval {
        min(60 * pow(2, Double(max(times, 1) - 1)), 3600)
    }

    static func isRejected(since: Date, times: Int, now: Date) -> Bool {
        (0..<rejectionLifetime(times: times)).contains(now.timeIntervalSince(since))
    }

    enum Discovery: Equatable {
        /// 正在等的那台就在旁邊：取消待命連線重連。
        case reconnect
        /// 正在試別台時，找到自己的了。
        case backToOwn
        /// 不是記住的那台：先等一下自己的。
        case waitForOwn
        /// 沒有記住的，或已經在試別台：換這台。
        case tryOther
    }

    /// 掛著待命連線同時搜尋時，找到一台 Mac。
    static func discovered(_ found: UUID, waitingFor current: UUID, own: UUID?) -> Discovery {
        if found == current { return .reconnect }
        if found == own { return .backToOwn }
        return current == own ? .waitForOwn : .tryOther
    }

    // MARK: - 斷線之後

    enum AfterDisconnect: Equatable {
        /// 藍牙關著：只收拾，不改狀態也不重連。關藍牙時斷線的回報可能晚到，會把「藍牙沒有開啟」蓋成「連線中」。
        case cleanUp
        case reconnect
        case idle
    }

    static func afterDisconnect(poweredOn: Bool, willReconnect: Bool) -> AfterDisconnect {
        guard poweredOn else { return .cleanUp }
        return willReconnect ? .reconnect : .idle
    }

    /// 剛斷線、正在自己連回來的這段時間（藍牙偶爾斷一兩秒，實測 1.6～2.1 秒），畫面照常可以操作，按下的指令連回來後照做。
    /// 超過才說「連不上」。只有原本連著的才起算：重連途中再斷不延長，不然一直斷的話永遠不會說連不上。
    static let recoveringTime: TimeInterval = 4

    /// 用完就斷的手錶：沒有指令在等就停止搜尋、放掉連線。
    static func shouldGoIdle(keepConnected: Bool, waiting: Bool) -> Bool {
        !keepConnected && !waiting
    }

    /// 搜尋落空之後要說什麼原因。已經知道確切原因的不要蓋掉；「Presence 沒有開」只在還沒重新連過 Mac 時留著
    /// （`backingOff`），連也連不到就是 Mac 不在附近了。
    static func problemAfterEmptyScan(_ current: LinkProblem?, backingOff: Bool) -> LinkProblem {
        switch current {
        case nil: .macNotFound
        case .presenceNotRunning where !backingOff: .macNotFound
        case .some(let known): known
        }
    }

    /// 藍牙現在的狀態一定送不出去，就不要等。狀態還不確定（App 剛啟動、藍牙正在重設）的照等。
    static func failure(for state: CBManagerState?) -> LinkCentral.Failure? {
        switch state {
        case .poweredOff, .unsupported: .bluetoothUnavailable
        case .unauthorized: .unauthorized
        default: nil
        }
    }
}
