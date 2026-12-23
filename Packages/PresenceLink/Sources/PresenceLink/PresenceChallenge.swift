import Foundation
import Security

/// Mac 端的在場確認：解鎖前發出一個隨機挑戰，只有用配對金鑰加密送回同一個挑戰的裝置才算數。
///
/// 只看訊號強弱的話，偽造藍牙訊號就能讓 Mac 解鎖；挑戰每次都不同、只收一次、
/// 而且要在時限內回來，舊的回應重送也沒用。
public struct PresenceChallenge: Sendable {
    public let nonce: Data
    public let issuedAt: Date
    /// 已經送出挑戰的連線（CBCentral 的 identifier）。
    public private(set) var sentTo: Set<UUID> = []

    public init(nonce: Data = PresenceChallenge.randomNonce(), issuedAt: Date = Date()) {
        self.nonce = nonce
        self.issuedAt = issuedAt
    }

    /// 記下送給了哪條連線；已經送過就回傳 false。
    public mutating func markSent(to central: UUID) -> Bool {
        sentTo.insert(central).inserted
    }

    /// 那條連線重建了（斷線重連）：上次送的挑戰多半沒到，下次要再送。
    public mutating func forget(_ central: UUID) {
        sentTo.remove(central)
    }

    /// 還沒等到回應時，發出後 1.5 秒、4 秒各再送一次同一個挑戰：通知偶爾會掉，不重送就要等到時限過了才能再試。
    /// 正常 0.5 秒內就回來。重送不影響安全：同一個挑戰只認第一個回應，時限也照第一次發出算。
    public static let resendTimes: [TimeInterval] = [1.5, 4]

    /// 下一次重送還要等幾秒；nil 是不用再送了。`resent` 是已經重送過幾次，`finished` 是已經有回應或取消了。
    public func nextResend(resent: Int, at now: Date, finished: Bool) -> TimeInterval? {
        guard !finished, Self.resendTimes.indices.contains(resent) else { return nil }
        return max(0, Self.resendTimes[resent] - now.timeIntervalSince(issuedAt))
    }

    public func accepts(_ response: Data, at now: Date, within lifetime: TimeInterval) -> Bool {
        response == nonce && now >= issuedAt && now.timeIntervalSince(issuedAt) <= lifetime
    }

    public static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return withUnsafeBytes(of: UUID().uuid) { Data($0) }
        }
        return Data(bytes)
    }
}
