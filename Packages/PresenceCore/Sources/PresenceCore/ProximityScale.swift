import Foundation

/// 總覽的距離尺：把一台裝置的訊號，依它自己的門檻換成尺上的位置。
/// 左端是 Mac，越右越遠。每台門檻不同，所以同樣的訊號在尺上的位置也不同；看尺就知道會不會鎖。
public struct ProximityScale: Sendable, Equatable {
    public enum Zone: Sendable, Equatable {
        /// 在旁邊：夠近，可以解鎖。
        case near
        /// 中間：維持現狀。
        case middle
        /// 離開：開始倒數鎖定。
        case away
    }

    /// 三段各佔全長多少。
    public static let nearWidth = 0.42
    public static let middleWidth = 0.24
    public static let awayWidth = 0.34
    /// 收得到訊號時最右只到這裡；最右端留給「沒訊號」。
    private static let weakest = 0.96
    /// 近、遠兩段各用多少 dB 走完。
    private static let span = 20.0

    public let unlockRSSI: Int
    public let lockRSSI: Int

    public init(unlockRSSI: Int, lockRSSI: Int) {
        self.unlockRSSI = unlockRSSI
        self.lockRSSI = lockRSSI
    }

    /// 剛好等於門檻時的歸屬跟 `PresenceEngine` 一致：等於解鎖門檻就能解，等於鎖定門檻還不會鎖。
    public func zone(of rssi: Int?) -> Zone {
        guard let rssi else { return .away }
        if rssi >= unlockRSSI { return .near }
        return rssi < lockRSSI ? .away : .middle
    }

    /// 0 是 Mac 旁邊，1 是最遠；沒訊號是 1。
    public func position(of rssi: Int?) -> Double {
        guard let rssi else { return 1 }
        let value = Double(rssi), unlock = Double(unlockRSSI), lock = Double(lockRSSI)
        let farStart = Self.nearWidth + Self.middleWidth
        switch zone(of: rssi) {
        case .near:
            return Self.nearWidth * (1 - min((value - unlock) / Self.span, 1))
        case .middle:
            return Self.nearWidth + Self.middleWidth * (unlock - value) / (unlock - lock)
        case .away:
            return farStart + (Self.weakest - farStart) * min((lock - value) / Self.span, 1)
        }
    }

    /// 多台的圖示不要疊在一起：保持左右順序，距離不夠就往兩邊推開，推得越少越好，也不超出兩端。
    /// - Parameters:
    ///   - positions: 每台在尺上的位置（0…1）。
    ///   - width: 尺的總寬。
    ///   - spacing: 圖示中心之間至少隔多遠。
    ///   - inset: 圖示中心離兩端至少多遠（放得下名稱的一半）。
    /// - Returns: 每台圖示中心的橫向位置，順序跟傳入的一樣。放不下時平均分配。
    public static func spread(_ positions: [Double], width: Double, spacing: Double, inset: Double = 0) -> [Double] {
        guard !positions.isEmpty else { return [] }
        let low = min(inset, width / 2), high = max(width - inset, width / 2)
        let gaps = Double(positions.count - 1)
        let step = gaps > 0 ? min(spacing, (high - low) / gaps) : 0
        let order = positions.indices.sorted { (positions[$0], $0) < (positions[$1], $1) }

        // 先扣掉各自該讓出的間距，問題就變成「找最接近、而且不遞減的一組數」；
        // 順序顛倒的相鄰幾台合成一群，一起放在平均的位置
        var groups: [(sum: Double, count: Int)] = []
        for (rank, index) in order.enumerated() {
            var group = (sum: positions[index] * width - Double(rank) * step, count: 1)
            while let last = groups.last, last.sum / Double(last.count) > group.sum / Double(group.count) {
                group = (last.sum + group.sum, last.count + group.count)
                groups.removeLast()
            }
            groups.append(group)
        }
        let bases = groups.flatMap { Array(repeating: $0.sum / Double($0.count), count: $0.count) }
        var result = positions
        for (rank, index) in order.enumerated() {
            result[index] = min(max(bases[rank], low), high - gaps * step) + Double(rank) * step
        }
        return result
    }
}

/// 尺上的一個圖示。訊號每秒都在跳，換段或差很多才移動，否則人沒動、圖示一直晃。
public struct ProximityMarker: Sendable, Equatable {
    /// 差這麼多 dB 以上才移動。
    private static let step = 5
    /// 安靜這麼久才當作沒訊號。手錶平常就 5 到 10 秒才一筆，中間沒有新的不代表不見了。
    private static let silence: TimeInterval = 20

    /// 目前畫面上採用的訊號；nil 是沒訊號，放最右並變淡。
    public private(set) var rssi: Int?

    public init() {}

    /// 每秒更新一次。`silentFor`：這台已經多久沒收到訊號（`PresenceEngine.silence`）。
    public mutating func update(rssi newValue: Int?, silentFor: TimeInterval, scale: ProximityScale) {
        guard let newValue else {
            if silentFor >= Self.silence { rssi = nil }
            return
        }
        if let rssi, scale.zone(of: rssi) == scale.zone(of: newValue), abs(newValue - rssi) < Self.step { return }
        rssi = newValue
    }
}
