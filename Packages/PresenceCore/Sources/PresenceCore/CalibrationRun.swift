import Foundation

/// 量一次座位與門口的訊號，算出每台裝置的門檻。一個人就能做完：坐好、走到門口站一下、再走回來。
///
/// 收滿筆數就好，不看秒數：手錶放下時 5 到 10 秒才一筆，固定量 8 秒一定不夠。
/// 每台分開算，某一台沒收到就沿用它原本的設定，不影響別台。
public struct CalibrationRun: Sendable {
    public enum Phase: Sendable, Equatable {
        /// 坐好別動。
        case sitting
        /// 座位量好了，等使用者按「開始」再走。
        case readyToWalk
        /// 走到門口站一下，再走回來。
        case walking
        case finished
    }

    public enum Outcome: Sendable, Equatable {
        case thresholds(unlock: Int, lock: Int)
        /// 兩個地方的訊號差不多，套用了只會亂鎖亂解。請使用者走遠一點再試。
        case tooSimilar
        /// 沒收到（足夠的）訊號，沿用原本的設定。
        case notHeard
    }

    public struct DeviceResult: Sendable, Equatable {
        /// 座位的訊號中位數。
        public let near: Int?
        /// 走這一趟最弱的一段。
        public let far: Int?
        public let outcome: Outcome

        /// 門口的訊號其實還比鎖定門檻強（門檻要跟解鎖拉開才不會反覆鎖），所以站在那裡不一定會鎖。
        /// 可以套用，但要建議走遠一點再量。
        public var farMayNotLock: Bool {
            guard let far, case .thresholds(_, let lock) = outcome else { return false }
            return far >= lock
        }
    }

    /// 每台收到這麼多筆就夠。
    public static let neededSamples = 8
    /// 稀疏的裝置等到時間到時，有這麼多筆也算。
    public static let minimumSamples = 3
    public static let sittingLimit: TimeInterval = 40
    public static let walkingLimit: TimeInterval = 90
    /// 遠近至少要差這麼多 dB，量出來的門檻才有意義。
    public static let minimumDrop = 8
    /// 走到門口之前就完全收不到訊號時，當作這麼弱。
    public static let silentRSSI = -95
    /// 鎖定門檻最多比解鎖門檻低這麼多。門口幾乎收不到時照公式會低到 -92，走出去好一陣子都還算「在」。
    private static let maximumSpread = 25
    /// 走路途中安靜這麼久（或平常間隔的 3 倍），代表已經走到收不到的地方，不是剛好漏了一兩筆。
    private static let lostAfter: TimeInterval = 10
    /// 座位的訊號量了這麼久還沒好，補一句「手錶比較慢，再等一下」。
    private static let slowAfter: TimeInterval = 15
    private static let segmentLength: TimeInterval = 8
    /// 比座位弱不到這麼多就算走回來了，持續 `backDuration` 秒才結束。
    private static let backMargin = 4
    private static let backDuration: TimeInterval = 3
    /// 最弱的一段這麼久沒有再變弱，代表已經站定了。
    private static let settleDuration: TimeInterval = 5

    private struct Track: Sendable {
        var near: [Int] = []
        var nearStartedAt: Date?
        var nearEndedAt: Date?
        var walk: [RSSIWindow.Sample] = []
        var lowest: Int?
        var lowestAt: Date?
        var backSince: Date?

        var nearMedian: Int? {
            near.count >= CalibrationRun.minimumSamples ? CalibrationRun.median(near) : nil
        }

        var hasUsableFar: Bool {
            guard let nearMedian, let lowest else { return false }
            return nearMedian - lowest >= CalibrationRun.minimumDrop
        }

        /// 安靜多久才算走到收不到的地方。手錶本來就 5 到 10 秒一筆，要等久一點。
        var lostAfter: TimeInterval {
            guard let nearStartedAt, let nearEndedAt, near.count > 1 else { return CalibrationRun.lostAfter }
            return max(CalibrationRun.lostAfter, 3 * nearEndedAt.timeIntervalSince(nearStartedAt) / Double(near.count - 1))
        }
    }

    public private(set) var phase: Phase = .sitting
    private var phaseStartedAt: Date
    private var tracks: [UUID: Track]

    public init(devices: [UUID], at now: Date) {
        phaseStartedAt = now
        tracks = Dictionary(devices.map { ($0, Track()) }, uniquingKeysWith: { first, _ in first })
    }

    /// 座位那一段收到幾筆，給圓環用（最多 `neededSamples`）。
    public func collected(for device: UUID) -> Int {
        min(tracks[device]?.near.count ?? 0, Self.neededSamples)
    }

    /// 座位那一段量得比較久，該說一聲還在進行。
    public func isTakingLong(at now: Date) -> Bool {
        phase == .sitting && now.timeIntervalSince(phaseStartedAt) >= Self.slowAfter
    }

    /// 門口的訊號量到了，而且已經站定：可以叮一聲請他走回來。
    /// 還在變弱就先不叮，免得走到一半就回頭，量到的是半路上的訊號。
    public func canWalkBack(at now: Date) -> Bool {
        phase == .walking && tracks.values.contains { track in
            guard track.hasUsableFar, let at = track.lowestAt else { return false }
            return now.timeIntervalSince(at) >= Self.settleDuration
        }
    }

    public mutating func record(device: UUID, rssi: Int, at now: Date) {
        guard RSSIWindow.isValid(rssi) else { return }
        switch phase {
        case .sitting:
            tracks[device]?.near.append(rssi)
            if tracks[device]?.nearStartedAt == nil { tracks[device]?.nearStartedAt = now }
            tracks[device]?.nearEndedAt = now
        case .walking: recordWalk(device, rssi, at: now)
        case .readyToWalk, .finished: break
        }
        advance(at: now)
    }

    /// 定時呼叫（每秒左右），處理時間到。
    public mutating func tick(at now: Date) {
        advance(at: now)
    }

    /// 使用者按了「開始」，準備走到門口。
    public mutating func startWalking(at now: Date) {
        guard phase == .readyToWalk else { return }
        phase = .walking
        phaseStartedAt = now
    }

    /// 每台的結果；還沒結束，或沒有這台裝置時是 nil。
    public func result(for device: UUID) -> DeviceResult? {
        guard phase == .finished, let track = tracks[device] else { return nil }
        guard let near = track.nearMedian else { return DeviceResult(near: nil, far: nil, outcome: .notHeard) }
        guard let far = track.walk.isEmpty ? Self.silentRSSI : track.lowest else {
            return DeviceResult(near: near, far: nil, outcome: .notHeard)
        }
        return DeviceResult(near: near, far: far, outcome: Self.outcome(near: track.near, far: far))
    }

    /// 由兩個地方的訊號算出門檻。
    static func outcome(near samples: [Int], far: Int) -> Outcome {
        guard let near = median(samples), near - far >= minimumDrop else { return .tooSimilar }
        // 座位那幾秒手機剛好擺得正，之後放進口袋會弱一截，所以要放寬。但門口只弱一點的地方不能放寬太多，
        // 不然隔壁房也夠強：取遠近差距的五分之一，3 到 6 dB
        let unlock = near - min(max((near - far) / 5, 3), 6)
        return .thresholds(unlock: unlock, lock: max(min(far + 3, unlock - 5), unlock - maximumSpread))
    }

    /// 走著走著就收不到了：這也是「遠處」。不處理的話，走回來時只剩下強的訊號，會說兩個地方差不多、請他走更遠。
    private mutating func noteLostSignals(at now: Date) {
        for (id, track) in tracks {
            let heardAt = track.walk.last?.at ?? phaseStartedAt
            guard now.timeIntervalSince(heardAt) >= track.lostAfter else { continue }
            // 收不到的地方只會比斷掉前更弱，所以取斷掉前最弱的一筆；才走幾步就沒了的當作完全收不到
            let last = track.walk.suffix(Self.minimumSamples)
            let level = last.count < Self.minimumSamples ? Self.silentRSSI : last.map(\.rssi).min() ?? Self.silentRSSI
            guard level < track.lowest ?? 0 else { continue }
            tracks[id]?.lowest = level
            tracks[id]?.lowestAt = heardAt
        }
    }

    private mutating func recordWalk(_ device: UUID, _ rssi: Int, at now: Date) {
        noteLostSignals(at: now)   // 要在加進這一筆之前看，不然安靜的那段就看不出來了
        guard var track = tracks[device] else { return }
        defer { tracks[device] = track }
        track.walk.append(.init(rssi: rssi, at: now))

        // 取一段的中位數，走路時身體擋住一兩秒不算。8 秒內湊不到 3 筆的（手錶）就看最近 3 筆。
        // 剛起步那 8 秒還沒有完整的一段，先不算
        let recent = track.walk.filter { now.timeIntervalSince($0.at) <= Self.segmentLength }
        let segment = recent.count >= Self.minimumSamples ? recent : track.walk.suffix(Self.minimumSamples)
        if segment.count >= Self.minimumSamples, now.timeIntervalSince(phaseStartedAt) >= Self.segmentLength,
           let level = Self.median(segment.map(\.rssi)), level < track.lowest ?? 0 {
            track.lowest = level
            track.lowestAt = now
        }

        // 要先真的走遠過（量到能用的遠處值）才看有沒有走回來，否則人還坐著就結束了。
        // 看最近 3 筆的中位數，門口的一筆異常強訊號不會讓它提早結束
        if track.hasUsableFar, let near = track.nearMedian,
           let latest = Self.median(track.walk.suffix(Self.minimumSamples).map(\.rssi)), latest >= near - Self.backMargin {
            track.backSince = track.backSince ?? now
        } else {
            track.backSince = nil
        }
    }

    private mutating func advance(at now: Date) {
        let elapsed = now.timeIntervalSince(phaseStartedAt)
        switch phase {
        case .sitting:
            guard elapsed >= Self.sittingLimit || tracks.values.allSatisfy({ $0.near.count >= Self.neededSamples }) else { return }
            // 每一台都沒收到就不用走這一趟了
            phase = tracks.values.contains { $0.nearMedian != nil } ? .readyToWalk : .finished
        case .walking:
            noteLostSignals(at: now)
            // 任一台走回來就代表人回來了，不等比較慢的那台
            let isBack = tracks.values.contains { track in
                track.backSince.map { now.timeIntervalSince($0) >= Self.backDuration } ?? false
            }
            if isBack || elapsed >= Self.walkingLimit { phase = .finished }
        case .readyToWalk, .finished:
            break
        }
    }

    /// 偶數筆時取較弱的那一個，跟 `RSSIWindow` 一致。
    private static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[(values.count - 1) / 2]
    }
}
