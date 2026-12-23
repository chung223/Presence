import Foundation

/// iPhone 上的一則通知。寫什麼、響不響、要收掉哪些舊的，都在這裡決定；App 只負責交給系統。
///
/// 每一種用固定的編號：同一種只留最新一則，不會一天離開幾次就堆幾則。只寫發生了什麼事，不猜是誰、為什麼。
public struct PhoneNotice: Sendable, Equatable {
    public enum ID: String, Sendable, CaseIterable {
        /// 離開後自動鎖定。
        case locked = "presence.locked"
        /// 人不在時有人解鎖。不自動收掉，一定要讓人看到。
        case unlockedWhileAway = "presence.unlocked-while-away"
        /// 送出鎖定，但沒有真的鎖上。
        case lockFailed = "presence.lock-failed"
        /// 暫停中離開，Mac 還開著。
        case pausedAway = "presence.paused-away"
    }

    /// 帶「立即鎖定」按鈕的通知分類與動作的編號。
    public static let lockCategory = "presence.lock-now"
    public static let lockAction = "presence.lock-now.lock"
    public static var lockActionTitle: String { String(localized: "立即鎖定", bundle: .module) }

    public var id: ID
    public var title: String
    public var body: String
    /// false 用 `.passive`：不亮螢幕、不出聲，只留在通知中心。
    public var sound: Bool
    /// 要不要放「立即鎖定」按鈕（`lockCategory`）。
    public var offersLock: Bool

    public struct Plan: Sendable, Equatable {
        public var post: [PhoneNotice]
        /// 已經過時、要從通知中心收掉的。
        public var remove: [ID]
        /// 說過了、還沒解決的那件事。存起來，下一則狀態來時交回 `plan` 的 `told`；nil 是沒有這種事。
        public var told: String?
    }

    /// Mac 每送來一則狀態就算一次。App 正開著時不要發 `post`，`remove` 照做。
    ///
    /// `told`：上一次的 `Plan.told`。`LinkStatus.notice` 在事情解決之前每一則狀態都帶著（切換 App、藍牙重連都會來一則），
    /// 不比對的話，人在外面手機會為了同一件事一直響。
    public static func plan(for status: LinkStatus, told: String? = nil, now: Date) -> Plan {
        var post: [PhoneNotice] = []
        let ongoing = ongoing(status)
        let isNew = ongoing != told
        func add(_ id: ID, _ body: String, sound: Bool, offersLock: Bool) {
            post.append(PhoneNotice(id: id, title: status.macName, body: body, sound: sound, offersLock: offersLock))
        }

        switch status.event {
        case .lockedAway:
            add(.locked, lockedText(status.mac), sound: false, offersLock: false)
        case .unlockedWhileAway:
            // 有時間的是補送的：發生時手機不在範圍內，現在才知道
            let body = status.eventAt.map {
                String(localized: "你離開時，\(StatusClock.text($0, now: now)) 有人解鎖了 Mac", bundle: .module)
            } ?? String(localized: "你不在附近時，有人解鎖了 Mac", bundle: .module)
            // 補送時 Mac 可能早就又鎖上了，不要再叫人鎖一次
            add(.unlockedWhileAway, body, sound: true, offersLock: status.eventAt == nil || !status.locked)
        case .lockedManually, .unlocked, nil:
            break
        }

        switch status.noticeKind {
        case .lockFailed where isNew:
            add(.lockFailed, LockCardState.Failure.notLocked.message, sound: true, offersLock: true)
        case .pausedAway where isNew:
            let body = status.pausedUntil.map {
                String(localized: "你離開了，Mac 還開著，暫停到 \(StatusClock.text($0, now: now))", bundle: .module)
            } ?? String(localized: "你離開了，Mac 還開著", bundle: .module)
            add(.pausedAway, body, sound: true, offersLock: true)
        case .lockFailed, .pausedAway, nil:
            break
        }

        let posted = Set(post.map(\.id))
        var remove = ID.allCases.filter { !posted.contains($0) && isOutdated($0, status) }
        // Mac 說沒鎖上之後，人回來了、Mac 也不再提醒。手機自己發的「沒有鎖定」（從控制中心按的）不能這樣收：
        // 按的人可能還在附近、正要走
        if told?.hasPrefix(LinkNotice.lockFailed.rawValue) == true, ongoing == nil, status.presence == .near, !remove.contains(.lockFailed) {
            remove.append(.lockFailed)
        }
        return Plan(post: post, remove: remove, told: ongoing)
    }

    /// 同一次暫停、同一次沒鎖上都是同一件事。後面接的時間是分辨「又發生一次」用的：中間那段手機可能沒連著。
    private static func ongoing(_ status: LinkStatus) -> String? {
        guard let kind = status.noticeKind else { return nil }
        let mark = switch kind {
        case .lockFailed: status.mac?.lastLockedAt
        case .pausedAway: status.pausedUntil
        }
        return "\(kind.rawValue) \(mark.map { Int($0.timeIntervalSince1970) } ?? 0)"
    }

    private static func isOutdated(_ id: ID, _ status: LinkStatus) -> Bool {
        switch id {
        case .locked:
            switch status.event {
            case .unlocked, .lockedManually: true
            case .unlockedWhileAway: !status.locked
            case .lockedAway: false
            // 解鎖的那則沒收到（回來時手機比 Mac 晚連上）：人在、又沒鎖，就是已經回來了
            case nil: !status.locked && status.presence == .near
            }
        case .lockFailed:
            status.locked || status.event == .unlocked
        case .pausedAway:
            status.locked || status.event == .unlocked || status.presence == .near || status.pausedUntil == nil
        case .unlockedWhileAway:
            false
        }
    }

    /// 電量只在快沒電又沒在充時才講：人已經離開了，這時還來得及回去插電。
    private static func lockedText(_ mac: MacInfo?) -> String {
        guard let battery = mac?.battery, battery <= 20, mac?.charging != true else {
            return String(localized: "已自動鎖定", bundle: .module)
        }
        return String(localized: "已自動鎖定，電量剩 \(battery)%，沒在充電", bundle: .module)
    }

    /// 從通知、控制中心或小工具按「立即鎖定」的結果，換掉原本那一則；還在等的時候是 nil。
    /// 沒有原本的通知（從控制中心按的）就用預設的編號，而且只有失敗才需要發。
    public static func lockResult(_ phase: LockCardState.Phase, macName: String, replacing id: ID = .lockFailed) -> PhoneNotice? {
        let body: String
        switch phase {
        case .idle, .sending, .searching, .confirming:
            return nil
        case .locked:
            return PhoneNotice(id: id, title: macName, body: String(localized: "Mac 已鎖定", bundle: .module), sound: false, offersLock: false)
        case .failed(.notSent(let reason)):
            // 原因不一定是連不上，也可能是藍牙沒開、Mac 不接受
            body = String(localized: "沒有鎖定：\(reason)", bundle: .module)
        case .failed(let failure):
            body = failure.message
        }
        return PhoneNotice(id: id, title: macName, body: body, sound: true, offersLock: true)
    }
}
