import Foundation
import Testing
@testable import PresenceCore

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

@Suite("補送沒送到的解鎖通知")
struct UndeliveredAlertTests {
    @Test("手錶先連上：不送也不清，手機後來連上仍收得到")
    func watchDoesNotConsumeIt() {
        let alert = UndeliveredAlert(at: t0)
        #expect(alert.disposition(isWatch: true, at: t0 + 600) == .hold)
        #expect(alert.disposition(isWatch: false, at: t0 + 601) == .deliver)
    }

    @Test("解鎖後兩分鐘內手機就連上，多半是本人，不送")
    func quickReconnectIsProbablyYou() {
        let alert = UndeliveredAlert(at: t0)
        #expect(alert.disposition(isWatch: false, at: t0 + 90) == .drop)
        // 手錶兩分鐘內連上不能替手機決定
        #expect(alert.disposition(isWatch: true, at: t0 + 90) == .hold)
    }

    @Test("一天後就不說了")
    func expires() {
        let alert = UndeliveredAlert(at: t0)
        #expect(alert.disposition(isWatch: false, at: t0 + 24 * 3600 + 1) == .drop)
        #expect(alert.disposition(isWatch: true, at: t0 + 24 * 3600 + 1) == .drop)
    }

    @Test("發生好幾次只留最新的時間；隔太久的不累計")
    func counts() {
        var alert = UndeliveredAlert(at: t0)
        alert.add(at: t0 + 60)
        #expect(alert.count == 2)
        #expect(alert.at == t0 + 60)
        alert.add(at: t0 + 60 + 25 * 3600)
        #expect(alert.count == 1)
    }
}

@Suite("貼近時哪一台最強")
struct ClosestDeviceTests {
    private let phone = UUID()
    private let other = UUID()

    private func run(_ readings: [(TimeInterval, [UUID: Int])]) -> [UUID?] {
        var closest = ClosestDevice()
        return readings.map { closest.update($0.1, at: t0 + $0.0) }
    }

    @Test("差 12 dB、滿 3 秒才標")
    func clearWinner() {
        let result = run((0...4).map { (TimeInterval($0), [phone: -40, other: -52]) })
        #expect(result == [nil, nil, nil, phone, phone])
    }

    @Test("只差 6 dB 不標")
    func tooClose() {
        #expect(run((0...10).map { (TimeInterval($0), [phone: -40, other: -46]) }).allSatisfy { $0 == nil })
    }

    @Test("中間輸了一次就重新計時")
    func interrupted() {
        let result = run([(0, [phone: -40, other: -52]), (1, [phone: -40, other: -52]), (2, [phone: -50, other: -52]),
                          (3, [phone: -40, other: -52]), (5, [phone: -40, other: -52]), (6, [phone: -40, other: -52])])
        #expect(result == [nil, nil, nil, nil, nil, phone])
    }

    @Test("換成另一台最強，要重新滿 3 秒")
    func leaderChanges() {
        let result = run([(0, [phone: -40, other: -60]), (3, [phone: -40, other: -60]),
                          (4, [phone: -60, other: -40]), (7, [phone: -60, other: -40])])
        #expect(result == [nil, phone, nil, other])
    }

    @Test("只有一台也要夠強；一台都沒有是 nil")
    func aloneOrNone() {
        #expect(run([(0, [phone: -45]), (3, [phone: -45])]) == [nil, phone])
        #expect(run([(0, [phone: -80]), (3, [phone: -80])]) == [nil, nil])
        #expect(run([(0, [:]), (3, [:])]) == [nil, nil])
    }
}

@Suite("紀錄依日期分段")
struct DaySectionTests {
    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    @Test("跨午夜分成兩天，新的在前面")
    func acrossMidnight() throws {
        let taipei = calendar("Asia/Taipei")
        let midnight = try #require(taipei.date(from: DateComponents(year: 2026, month: 12, day: 23)))
        let sections = DaySection.split([midnight - 60, midnight - 1, midnight, midnight + 60], calendar: taipei) { $0 }
        #expect(sections.map(\.items) == [[midnight + 60, midnight], [midnight - 1, midnight - 60]])
        #expect(sections[0].day == midnight)
    }

    @Test("同一批時間換了時區，分段跟著變")
    func timeZoneChanges() throws {
        let taipei = calendar("Asia/Taipei")
        let midnight = try #require(taipei.date(from: DateComponents(year: 2026, month: 12, day: 23)))
        let dates = [midnight - 60, midnight + 60]
        #expect(DaySection.split(dates, calendar: taipei) { $0 }.count == 2)
        #expect(DaySection.split(dates, calendar: calendar("America/Los_Angeles")) { $0 }.count == 1)
    }

    @Test("同一秒的兩筆，後寫的在上面；空的就沒有分段")
    func sameSecond() {
        let items = [(1, t0), (2, t0)]
        #expect(DaySection.split(items.map(\.0)) { _ in t0 }.first?.items == [2, 1])
        #expect(DaySection<Int>.split([]) { _ in t0 }.isEmpty)
    }
}
