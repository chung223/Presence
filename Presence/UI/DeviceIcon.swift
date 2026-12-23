import Foundation

/// 從名稱猜是哪一種裝置，清單上才一眼認得出自己的手機或手錶。藍牙廣播裡沒有種類，只能看名稱；
/// 使用者可以自己改名，所以中文的說法也認。
enum DeviceIcon {
    private static let known: [(words: [String], symbol: String)] = [
        (["watch", "手錶"], "applewatch"),
        (["ipad", "平板"], "ipad"),
        (["airpods"], "airpods.pro"),
        // 要排在手機前面：「headphone」裡也有 phone
        (["headphone", "buds", "耳機"], "headphones"),
        (["phone", "手機"], "iphone"),
        (["keyboard", "鍵盤"], "keyboard"),
        (["mouse", "滑鼠"], "computermouse"),
        (["macbook"], "laptopcomputer"),
        (["homepod"], "homepod"),
    ]

    static func symbol(for name: String?) -> String {
        guard let name = name?.lowercased() else { return other }
        return known.first { $0.words.contains(where: name.contains) }?.symbol ?? other
    }

    /// 認不出來的。
    private static let other = "dot.radiowaves.left.and.right"
}
