import Foundation

/// 保留一段時間內的 RSSI 樣本，取中位數。中位數不會被單筆異常的強訊號拉高。
public struct RSSIWindow: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public let rssi: Int
        public let at: Date
    }

    public var duration: TimeInterval
    public private(set) var samples: [Sample] = []

    public init(duration: TimeInterval) {
        self.duration = duration
    }

    /// RSSI 必須是負值；0 或正值、以及 -127（無法取得）都不是有效讀數。
    public static func isValid(_ rssi: Int) -> Bool {
        rssi < 0 && rssi > -127
    }

    public mutating func add(_ rssi: Int, at date: Date) {
        guard Self.isValid(rssi) else { return }
        samples.append(Sample(rssi: rssi, at: date))
        prune(now: date)
    }

    public mutating func prune(now: Date) {
        samples.removeAll { now.timeIntervalSince($0.at) > duration }
    }

    public mutating func removeAll() {
        samples.removeAll()
    }

    public var count: Int { samples.count }

    public var latest: Sample? { samples.last }

    /// 中位數。偶數筆時取較弱的那一個，不取平均：4 筆裡有 2 筆異常強訊號也不會被拉高。
    public var median: Int? {
        Self.median(of: samples)
    }

    /// 最近 `count` 筆的中位數；不足 `count` 筆時是 nil。
    public func median(ofLast count: Int) -> Int? {
        guard count > 0, samples.count >= count else { return nil }
        return Self.median(of: samples.suffix(count))
    }

    /// 最近 `seconds` 秒內的中位數；不足 `minimum` 筆時是 nil。
    public func median(within seconds: TimeInterval, of now: Date, minimum: Int) -> Int? {
        let recent = samples.drop { now.timeIntervalSince($0.at) > seconds }
        return recent.count >= max(minimum, 1) ? Self.median(of: recent) : nil
    }

    private static func median(of samples: some Collection<Sample>) -> Int? {
        guard samples.isEmpty == false else { return nil }
        let sorted = samples.map(\.rssi).sorted()
        return sorted[(sorted.count - 1) / 2]
    }
}
