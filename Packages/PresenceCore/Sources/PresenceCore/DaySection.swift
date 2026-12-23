import Foundation

/// 事件紀錄的一天。
public struct DaySection<Item: Sendable>: Sendable, Identifiable {
    /// 那天的開始（當地時間）。
    public let day: Date
    /// 新的在前面。
    public let items: [Item]

    public var id: Date { day }

    /// 依當地日期分段，最近的一天在最前面。`items` 不必先排好。
    public static func split(_ items: [Item], calendar: Calendar = .current, date: (Item) -> Date) -> [DaySection] {
        Dictionary(grouping: items) { calendar.startOfDay(for: date($0)) }
            .map { day, items in
                // 同一秒的兩筆照原本的先後反過來，後寫的在上面
                DaySection(day: day, items: items.enumerated().sorted { a, b in
                    let (x, y) = (date(a.element), date(b.element))
                    return x == y ? a.offset > b.offset : x > y
                }.map(\.element))
            }
            .sorted { $0.day > $1.day }
    }
}
