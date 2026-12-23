import CoreBluetooth
import Foundation

/// Mac 退回一筆寫入的原因，放在藍牙寫入回應的錯誤碼裡（0x80 以上是留給 App 自己定義的）。
///
/// 舊版 Mac 一律回 `insufficientAuthentication`。那是藍牙標準裡「請先配對」的意思，iPhone 可能因此去做系統的藍牙配對，
/// 所以新版不再用它。舊版 iPhone 對任何錯誤的反應都一樣，換錯誤碼不影響。
public enum LinkRejection: Int, Sendable, CaseIterable {
    /// 不認得這個配對（Mac 上解除了，或根本是別人的 Mac）。
    case unknownPairing = 0x80
    /// 認得配對、也解得開，但兩邊的時間差太多（或同一筆太舊）。
    case clockSkew = 0x81
    /// 認得配對，但內容解不開。
    case undecodable = 0x82

    /// Mac 端 `respond(to:withResult:)` 用的錯誤碼。
    public var attError: CBATTError.Code {
        CBATTError.Code(rawValue: rawValue) ?? .insufficientAuthentication
    }
}

/// 一筆要等回應的寫入失敗了。
enum WriteFailure: Equatable, Sendable {
    /// Mac 上的 Presence 收到了，但不接受。nil 是舊版 Mac，沒說原因。
    case rejected(LinkRejection?)
    /// 沒送到 Presence：服務換掉了、連線壞了。
    case undelivered

    init?(_ error: (any Error)?) {
        guard let error = error as NSError? else { return nil }
        guard error.domain == CBATTErrorDomain else {
            self = .undelivered
            return
        }
        if let reason = LinkRejection(rawValue: error.code) {
            self = .rejected(reason)
            return
        }
        // 舊版 Mac 只回第一種；另外兩種是 iPhone 自己去做系統配對失敗時可能換成的錯誤
        let legacy: [CBATTError.Code] = [.insufficientAuthentication, .insufficientAuthorization, .insufficientEncryption]
        self = legacy.contains { $0.rawValue == error.code } ? .rejected(nil) : .undelivered
    }
}

extension LinkCommand {
    /// 做兩次就錯的指令（翻兩頁、黑畫面又亮回來、大聲兩格）。Mac 用編號擋掉重複的，但 Presence 重開就忘了編號。
    var doublesIfRepeated: Bool {
        switch self {
        case .presenter, .volume(.step): true
        default: false
        }
    }
}

/// 指令送出去之後，下一步該做什麼。
///
/// 正常一來一回是 34～140 毫秒。以前沒收到回覆就一路等到期限（5～10 秒），畫面還顯示「已連線」，下一個指令再等一次。
enum LinkSendPlan {
    struct Timing: Sendable {
        /// 系統說 Mac 收到了，這麼久還沒有回覆就是回覆掉了。
        var reply: TimeInterval = 1.2
        /// 這麼久連「收到」都沒有。藍牙規定一次只能有一筆沒確認的，再寫、再查服務都只會排在它後面，只能斷線重來。
        var ack: TimeInterval = 2.5
    }

    enum Step: Equatable {
        /// 再等這麼久才需要重新判斷。
        case wait(TimeInterval)
        /// 用同一個編號再寫一次。Mac 認得重複的，只回覆、不會再做一次。
        case rewrite
        /// 連線留著，重新查服務、打招呼（約 0.4 秒），就緒後再用同一個編號送。
        case relink
        /// 斷線重來（約 2 秒）。
        case disconnect
        /// 舊版 Mac 退回重複的編號：代表上一次已經收到了，改問一次現在的狀態。
        case askStatus
        case giveUp
    }

    /// - acked: 系統有沒有回報 Mac 收到這次寫入。
    /// - elapsed: 還沒確認時從寫出去算起，確認後從確認那一刻算起。
    /// - attempt: 這個編號總共寫了幾次。
    /// - relinked: 這條連線已經重新查過一次服務，還是不通。
    static func next(acked: Bool, elapsed: TimeInterval, attempt: Int, error: WriteFailure?, relinked: Bool,
                     timing: Timing = Timing()) -> Step {
        let repair: Step = relinked ? .disconnect : .relink
        switch error {
        // 不認得配對：重新打一次招呼，由打招呼那邊判斷是真的不認得，還是一時讀不到
        case .undelivered, .rejected(.unknownPairing): return repair
        case .rejected(nil) where attempt > 1: return .askStatus
        case .rejected: return .giveUp
        case nil: break
        }
        guard acked else { return elapsed < timing.ack ? .wait(timing.ack - elapsed) : .disconnect }
        guard elapsed >= timing.reply else { return .wait(timing.reply - elapsed) }
        return attempt == 1 ? .rewrite : repair
    }

    /// 連線重來過之後還能不能再送。`links` 是這個編號已經在幾輪連線上寫過：
    /// 做兩次就錯的指令只再送一次，不然 Presence 剛好一直重開時會翻好幾頁。
    static func maySend(_ command: LinkCommand, afterLinks links: Int) -> Bool {
        !command.doublesIfRepeated || links < 2
    }
}

/// 寫出去、還沒收到系統確認的寫入，照順序。
///
/// 重新查服務時，前一輪寫的還在路上：它的結果晚到時不能算在新一輪的打招呼頭上，
/// 不然會以為 Mac 不認得這支手機。所以每一筆記著是哪一輪、寫在哪個特徵。
struct WriteLedger {
    struct Entry {
        let request: UUID
        let round: Int
        /// 留著物件本身，不只留識別碼：放掉之後，新的特徵可能剛好用到同一個位址。
        fileprivate let channel: AnyObject
    }

    private var entries: [Entry] = []

    mutating func add(_ request: UUID, round: Int, on channel: AnyObject) {
        entries.append(Entry(request: request, round: round, channel: channel))
    }

    mutating func complete(on channel: AnyObject) -> Entry? {
        guard let index = entries.firstIndex(where: { $0.channel === channel }) ?? entries.indices.first else { return nil }
        return entries.remove(at: index)
    }

    mutating func removeAll() {
        entries = []
    }
}
