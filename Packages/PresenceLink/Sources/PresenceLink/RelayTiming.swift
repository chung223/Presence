import Foundation

/// 手錶送指令的時限：先請 iPhone 代送，沒有成功再自己用藍牙連 Mac。
///
/// iPhone 一定要比手錶早放棄。反過來的話（以前 iPhone 等 10 秒、手錶等 8 秒），手錶已經改走自己的藍牙，
/// iPhone 才把同一個指令送到。翻頁類寧可早點說失敗：晚好幾秒才突然翻頁，比沒翻更糟。
/// 兩條路要用同一個 `LinkRequest` 編號，Mac 才認得出是同一件事。
public enum RelayTiming {
    /// iPhone 代送時給 `LinkCentral.send` 的時限。
    public static func phoneSend(_ command: LinkCommand) -> TimeInterval { command.isSlideControl ? 2.5 : 6 }

    /// 手錶等 iPhone 回覆的時限。
    public static func watchWait(_ command: LinkCommand) -> TimeInterval { command.isSlideControl ? 3.5 : 7 }

    /// 手錶自己直接連 Mac 的時限。
    public static func watchDirect(_ command: LinkCommand) -> TimeInterval { command.isSlideControl ? 3.5 : 10 }

    /// iPhone 收到手錶的指令時，還剩多久可以送；nil 表示手錶已經（或快要）放棄了，翻頁不要再送。
    /// 訊息可能晚到：iPhone App 是被這則訊息在背景叫醒的，還要先確認有沒有 Pro。
    /// `sentAt` 是手錶按下的時間（`LinkRequest.sentAt`）；舊版手錶 App 沒帶就傳 nil。
    public static func phoneRemaining(_ command: LinkCommand, sentAt: Date?, now: Date) -> TimeInterval? {
        let limit = phoneSend(command)
        // 鎖定、暫停晚一點到也對，重複也只會做一次，照樣試到底
        guard command.isSlideControl, let sentAt else { return limit }
        let margin = watchWait(command) - limit
        let left = min(limit, watchWait(command) - margin / 2 - now.timeIntervalSince(sentAt))
        return left > 0.3 ? left : nil
    }
}

extension LinkCommand {
    /// 會動到投影片的按鍵：翻頁、跳頁、黑畫面、開始與結束播放。過了幾秒才做就不是使用者要的了。
    public var isSlideControl: Bool {
        switch self {
        case .presenter, .goToSlide: true
        default: false
        }
    }
}
