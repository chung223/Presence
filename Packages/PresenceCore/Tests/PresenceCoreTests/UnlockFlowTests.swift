import Foundation
import Testing
@testable import PresenceCore

struct UnlockIntentTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    @Test("螢幕亮起只給 10 秒；剛走回來又碰鍵盤，不會把 60 秒縮短")
    func deadlineKeepsTheLater() {
        var intent = UnlockIntent()
        intent.begin(.displayWoke, at: t0)
        #expect(intent.isActive(at: t0.addingTimeInterval(6)))
        #expect(intent.isActive(at: t0.addingTimeInterval(12)) == false)

        intent.begin(.arrived, at: t0)
        intent.begin(.displayWoke, at: t0.addingTimeInterval(5))
        #expect(intent.isActive(at: t0.addingTimeInterval(59)))
        intent.clear()
        #expect(intent.isActive(at: t0.addingTimeInterval(1)) == false)
    }

    @Test("系統時間被往回調時，意圖當作過期，不會一直有效")
    func clockSetBackExpiresTheIntent() {
        var intent = UnlockIntent()
        intent.begin(.arrived, at: t0)
        #expect(intent.isActive(at: t0.addingTimeInterval(-3600)) == false)
    }

    @Test("「訊號變弱」每個意圖只記一次，延長同一個意圖不重算")
    func weakSignalIsNotedOncePerIntent() {
        var intent = UnlockIntent()
        #expect(intent.shouldNoteWeakSignal() == false, "沒有意圖就不記")
        intent.begin(.arrived, at: t0)
        #expect(intent.shouldNoteWeakSignal() == true)
        intent.begin(.displayWoke, at: t0.addingTimeInterval(5))
        #expect(intent.shouldNoteWeakSignal() == false)
        intent.begin(.arrived, at: t0.addingTimeInterval(100))
        #expect(intent.shouldNoteWeakSignal() == true, "過期後是新的意圖")
    }

    @Test("使用者自己在打密碼就讓給他，這次亮起期間不再自動打字")
    func yieldsWhenTheUserTypes() {
        var intent = UnlockIntent()
        intent.watchKeys(from: 100)
        intent.begin(.displayWoke, at: t0)
        #expect(intent.yieldIfUserTyped(keyCount: 100) == false)
        #expect(intent.yieldIfUserTyped(keyCount: 101) == false, "第一下可能是叫醒螢幕的那下")
        intent.watchKeys(from: 101)   // 外接螢幕晚一點才又報一次亮起，基準不能跟著往後移
        #expect(intent.yieldIfUserTyped(keyCount: 102) == true)
        #expect(intent.isActive(at: t0) == false)
        intent.begin(.arrived, at: t0)
        #expect(intent.isActive(at: t0) == false)

        intent.reset()   // 螢幕暗掉
        intent.watchKeys(from: 102)
        intent.begin(.arrived, at: t0)
        #expect(intent.isActive(at: t0))
    }

    @Test("累計次數繞回 0 照樣算得出來；讀到比基準還小的值不當成在打字")
    func keyCounterWrapsAndResets() {
        var intent = UnlockIntent()
        intent.watchKeys(from: .max)
        #expect(intent.yieldIfUserTyped(keyCount: 1) == true)
        intent.reset()
        intent.watchKeys(from: 5000)
        #expect(intent.yieldIfUserTyped(keyCount: 0) == false)
    }

    @Test("Presence 自己打的字不算使用者在打；沒有基準就不猜")
    func ownKeysDoNotCount() {
        var intent = UnlockIntent()
        #expect(intent.yieldIfUserTyped(keyCount: 50) == false)
        intent.watchKeys(from: 50)
        intent.ignoreOwnKeys(upTo: 53)
        #expect(intent.yieldIfUserTyped(keyCount: 54) == false)
        #expect(intent.yieldIfUserTyped(keyCount: 55) == true)
    }

    @Test("只按了一下鍵：打密碼前要先刪掉那個字；沒按、按很多下、沒有基準都不刪")
    func oneStrayKeyIsCleared() {
        var intent = UnlockIntent()
        #expect(intent.hasStrayKey(keyCount: 51) == false)
        intent.watchKeys(from: 50)
        #expect(intent.hasStrayKey(keyCount: 50) == false)
        #expect(intent.hasStrayKey(keyCount: 51) == true)
        #expect(intent.hasStrayKey(keyCount: 52) == false, "兩下以上就是使用者自己在打，根本不會打密碼")
        #expect(intent.hasStrayKey(keyCount: 0) == false)
        intent.ignoreOwnKeys(upTo: 51)
        #expect(intent.hasStrayKey(keyCount: 51) == false)
    }
}

struct WatchUnlockWaitTests {
    /// 每 0.1 秒問一次，回傳第幾秒可以打字。`inProgress` 依經過的秒數回答。
    func typesAt(enabled: Bool?, streak: Int = 0, awakeBefore: TimeInterval? = nil, wokenByUser: Bool = false,
                 isRetry: Bool = false, inProgress: (Double) -> Bool? = { _ in nil }) -> Double {
        var wait = WatchUnlockWait(watchUnlockEnabled: enabled, typedStreak: streak,
                                   displayWokenByUser: wokenByUser, isRetry: isRetry)
        for tenth in 0...200 {
            let elapsed = Double(tenth) / 10
            let awake = awakeBefore.map { $0 + elapsed }
            if wait.decide(elapsed: elapsed, displayAwakeFor: awake, inProgress: inProgress(elapsed)) == .mayType { return elapsed }
        }
        return .infinity
    }

    @Test("讀不到系統的值就完全照舊：5 秒，連續 3 次自己打字後 1.5 秒")
    func unknownBehavesAsBefore() {
        #expect(typesAt(enabled: nil) == 5)
        #expect(typesAt(enabled: nil, streak: 2) == 5)
        #expect(typesAt(enabled: nil, streak: 3) == 1.5)
        #expect(typesAt(enabled: nil, awakeBefore: 4, wokenByUser: true) == 5)
    }

    @Test func turnedOffOnlyWaitsTheMinimum() {
        #expect(typesAt(enabled: false, inProgress: { _ in false }) == 1.5)
    }

    @Test("手錶正在解鎖時密碼欄是藏著的：學成 1.5 秒的人也要等它結束，最多 6 秒")
    func waitsWhileTheWatchIsTrying() {
        #expect(typesAt(enabled: true, streak: 3, inProgress: { $0 >= 0.2 }) == 6)
        let failed = typesAt(enabled: true, inProgress: { $0 >= 0.2 && $0 < 4 })
        #expect(abs(failed - 4.4) < 0.01, "結束後再等 0.4 秒，免得撞上手錶剛好成功")
        #expect(typesAt(enabled: true, inProgress: { $0 < 0.3 }) == 1.5, "很快就失敗，也不低於 1.5 秒")
    }

    @Test("使用者自己叫醒螢幕：從亮起算 5 秒，但至少 1.5 秒；重試與 Presence 叫醒的照樣等滿")
    func countsFromDisplayWakeOnlyWhenTheUserWokeIt() {
        let idle: (Double) -> Bool? = { _ in false }
        #expect(typesAt(enabled: true, awakeBefore: 2, wokenByUser: true, inProgress: idle) == 3)
        #expect(typesAt(enabled: true, awakeBefore: 9, wokenByUser: true, inProgress: idle) == 1.5)
        #expect(typesAt(enabled: true, awakeBefore: 9, wokenByUser: true, isRetry: true, inProgress: idle) == 5)
        #expect(typesAt(enabled: true, awakeBefore: 9, wokenByUser: false, inProgress: idle) == 5)
        #expect(typesAt(enabled: true, awakeBefore: 30, wokenByUser: true, inProgress: idle) == 5, "早就亮著，跟現在走過來的人無關")
    }

    @Test("叫醒後 1.8 秒內就解開的是 Touch ID，不讓等待時間恢復成 5 秒")
    func touchIDDoesNotResetTheStreak() {
        #expect(WatchUnlockWait.resetsTypedStreak(displayWasAsleep: true, unlockedAfter: 1) == false)
        #expect(WatchUnlockWait.resetsTypedStreak(displayWasAsleep: true, unlockedAfter: 2.3))
        #expect(WatchUnlockWait.resetsTypedStreak(displayWasAsleep: false, unlockedAfter: 1))
    }

    @Test func settleDelayOnlyFillsTheRest() {
        #expect(WatchUnlockWait.settleDelay(displayAwakeFor: nil) == 0.5)
        #expect(WatchUnlockWait.settleDelay(displayAwakeFor: 0.1) == 0.4)
        #expect(WatchUnlockWait.settleDelay(displayAwakeFor: 3) == 0)
    }
}

struct UnlockTraceTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    @Test("重試後時間仍從最初算起，留下的是最後一次的經過；存檔再讀回來一樣")
    func retryKeepsTheStartAndRoundTrips() throws {
        var trace = UnlockTrace(source: .arrived, at: t0)
        trace.mark(.displayOn, at: t0.addingTimeInterval(-3))
        trace.mark(.phoneAnswered, at: t0.addingTimeInterval(0.2))
        trace.phoneRSSI = -70
        trace.outcome = .weakSignal
        trace.beginRetry()
        trace.mark(.typingStarted, at: t0.addingTimeInterval(9.5))
        trace.mark(.phoneAnswered, at: t0.addingTimeInterval(6.1234))
        trace.mark(.phoneAnswered, at: t0.addingTimeInterval(8))
        trace.outcome = .unlocked

        #expect(trace.attempts == 2)
        #expect(trace.phoneRSSI == nil)
        #expect(trace.steps.map(\.step) == [.displayOn, .phoneAnswered, .typingStarted])
        #expect(trace.steps.map(\.milliseconds) == [0, 6123, 9500])
        #expect(try JSONDecoder().decode(UnlockTrace.self, from: JSONEncoder().encode(trace)) == trace)
    }

    @Test("看不懂的值（較新版本寫的）只略過那一欄，不讓整份紀錄讀不回來")
    func unknownValuesAreSkipped() throws {
        let json = Data(#"{"outcome":"somethingNew","source":"arrived","phoneRSSI":-58,"marks":{"displayOn":10,"newStep":20}}"#.utf8)
        let trace = try JSONDecoder().decode(UnlockTrace.self, from: json)
        #expect(trace.outcome == nil)
        #expect(trace.phoneRSSI == -58)
        #expect(trace.steps.map(\.milliseconds) == [10])
    }
}

struct MissedUnlockTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    @Test("自己解鎖後才說原因，隔天消失；順利自動解鎖就不說")
    func explainsOnlyAfterManualUnlock() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var missed = MissedUnlock()
        missed.note(.phoneNotConnected, at: t0)
        missed.note(.justTried, at: t0.addingTimeInterval(5))
        #expect(missed.message(at: t0, calendar: calendar) == nil, "還鎖著")
        missed.didUnlock(automatically: false, at: t0.addingTimeInterval(20))
        #expect(missed.message(at: t0.addingTimeInterval(60), calendar: calendar) == .phoneNotConnected)
        #expect(missed.message(at: t0.addingTimeInterval(86400), calendar: calendar) == nil)

        missed.didUnlock(automatically: true, at: t0.addingTimeInterval(100))
        #expect(missed.message(at: t0.addingTimeInterval(100), calendar: calendar) == nil)

        missed.note(.weakSignal, at: t0.addingTimeInterval(200))
        missed.didUnlock(automatically: false, at: t0.addingTimeInterval(4000))
        #expect(missed.message(at: t0.addingTimeInterval(4000), calendar: calendar) == nil, "太久以前的原因無關")
    }

    @Test func sameReasonNotifiesOncePerTenMinutes() {
        var missed = MissedUnlock()
        #expect(missed.shouldNotify(.phoneNotConnected, at: t0) == true)
        #expect(missed.shouldNotify(.phoneNotConnected, at: t0.addingTimeInterval(599)) == false)
        #expect(missed.shouldNotify(.stoppedAfterFailures, at: t0.addingTimeInterval(599)) == true)
        #expect(missed.shouldNotify(.phoneNotConnected, at: t0.addingTimeInterval(600)) == true)
    }
}
