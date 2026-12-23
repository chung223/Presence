import Foundation
import Testing
@testable import PresenceCore

struct AutomationTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 0)

    @Test func attemptsUnlockWhenCloseAndLocked() {
        let automation = Automation()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0))
    }

    @Test(arguments: [(false, true), (true, false), (false, false)])
    func doesNotAttemptWithoutEvidenceOrLock(canUnlock: Bool, screenLocked: Bool) {
        let automation = Automation()
        #expect(automation.shouldAttemptUnlock(canUnlock: canUnlock, screenLocked: screenLocked, at: t0) == false)
    }

    @Test("手動鎖定後，短暫訊號變弱不會解除保留", .bug("https://github.com/ts1/BLEUnlock/issues/137"))
    func manualLockSurvivesBriefDeparture() {
        var automation = Automation()
        automation.didLockManually(at: t0)
        automation.observe(.away(.weakSignal, since: t0), rearm: 30, at: t0.addingTimeInterval(10))
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(11)) == false)
    }

    @Test func manualLockIsReleasedAfterBeingAwayLongEnough() {
        var automation = Automation()
        automation.didLockManually(at: t0)
        automation.observe(.away(.signalLost, since: t0), rearm: 30, at: t0.addingTimeInterval(30))
        #expect(automation.manualHold == false)
    }

    @Test("早在手動鎖定之前就離開的時間不算數")
    func awayTimeBeforeManualLockDoesNotCount() {
        var automation = Automation()
        automation.didLockManually(at: t0.addingTimeInterval(100))
        automation.observe(.away(.signalLost, since: t0), rearm: 30, at: t0.addingTimeInterval(101))
        #expect(automation.manualHold)
        automation.observe(.away(.signalLost, since: t0), rearm: 30, at: t0.addingTimeInterval(130))
        #expect(automation.manualHold == false)
    }

    @Test func manualLockIsReleasedWhenScreenUnlocks() {
        var automation = Automation()
        automation.didLockManually(at: t0)
        automation.screenDidUnlock()
        #expect(automation.manualHold == false)
    }

    @Test("剛試過之後系統時間被往回調，不會一直擋到時間追上來")
    func clockSetBackDoesNotBlockAttempts() {
        var a = Automation()
        a.didAttemptUnlock(at: t0)
        #expect(a.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(-3600)))
    }

    @Test func cooldownBetweenAttempts() {
        var automation = Automation()
        automation.didAttemptUnlock(at: t0)
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(5)) == false)
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(10)))
    }

    @Test("還沒打字就停的嘗試不吃掉間隔，但手動鎖定與失敗停用照樣擋住")
    func cancelledAttemptCanRetryAtOnce() {
        var automation = Automation()
        automation.didAttemptUnlock(at: t0)
        automation.cancelAttempt()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(1)))

        var held = automation
        held.didLockManually(at: t0)
        held.cancelAttempt()
        #expect(held.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(1)) == false)

        automation.unlockAttemptFailed()
        automation.unlockAttemptFailed()
        automation.cancelAttempt()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0.addingTimeInterval(1)) == false)
    }

    @Test("失敗停用後驗證密碼：正確就恢復，一天最多兩次，隔天重算")
    func correctPasswordResumesTwiceADay() {
        var automation = Automation()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func blockThenRecheck(at now: Date) -> Bool {
            automation.unlockAttemptFailed()
            automation.unlockAttemptFailed()
            guard automation.beginPasswordRecheck(at: now, calendar: calendar) else { return false }
            return automation.didRecheckPassword(isCorrect: true, at: now, calendar: calendar) == .resumed
        }
        #expect(automation.beginPasswordRecheck(at: t0, calendar: calendar) == false, "沒停用就不驗")
        #expect(blockThenRecheck(at: t0))
        #expect(automation.isBlockedByFailures == false)
        #expect(blockThenRecheck(at: t0.addingTimeInterval(3600)))
        #expect(blockThenRecheck(at: t0.addingTimeInterval(7200)) == false)
        #expect(automation.isBlockedByFailures)
        automation.resetFailures()
        #expect(blockThenRecheck(at: t0.addingTimeInterval(86400)))
    }

    @Test("密碼真的改過：維持停用，同一次停用不再驗第二次")
    func wrongPasswordStaysBlockedAndIsCheckedOnce() {
        var automation = Automation()
        automation.unlockAttemptFailed()
        automation.unlockAttemptFailed()
        #expect(automation.beginPasswordRecheck(at: t0) == true)
        #expect(automation.didRecheckPassword(isCorrect: false, at: t0) == .passwordChanged)
        #expect(automation.isBlockedByFailures)
        automation.screenDidUnlock()
        #expect(automation.beginPasswordRecheck(at: t0.addingTimeInterval(60)) == false)

        automation.resetFailures()   // 驗證期間使用者自己重設了
        #expect(automation.didRecheckPassword(isCorrect: false, at: t0) == nil)
    }

    @Test("說得出為什麼沒自動解鎖；手動鎖定時不說訊號太弱")
    func blockerExplainsTheRightReason() {
        let automation = Automation()
        #expect(automation.unlockBlocker(under: UnlockConditions(), at: t0) == nil)

        func reason(_ automation: Automation = Automation(), _ change: (inout UnlockConditions) -> Void) -> UnlockBlocker? {
            var conditions = UnlockConditions()
            change(&conditions)
            return automation.unlockBlocker(under: conditions, at: t0)
        }
        #expect(reason { $0.unlockEnabled = false } == .turnedOff)
        #expect(reason { $0.suspendedByContext = true } == .suspended)
        #expect(reason { $0.accessibilityGranted = false } == .noAccessibility)
        #expect(reason { $0.hasPassword = false } == .noPassword)
        #expect(reason { $0.isClose = false } == .weakSignal)
        #expect(reason { $0.displayAsleep = true } == nil)
        #expect(reason { $0.displayAsleep = true; $0.wakesDisplay = false } == .displayAsleep)
        #expect(reason { $0.recentPhoneProblem = .phoneNotConnected } == .phoneNotConnected)
        #expect(reason { $0.typesPassword = false; $0.accessibilityGranted = false; $0.hasPassword = false } == nil)

        var locked = automation
        locked.didLockManually(at: t0)
        #expect(reason(locked) { $0.isClose = false } == .lockedByYou)
        var tried = automation
        tried.didAttemptUnlock(at: t0)
        #expect(reason(tried) { $0.recentPhoneProblem = .phoneNoResponse } == .phoneNoResponse)
        #expect(reason(tried) { _ in } == .justTried)
    }

    @Test("密碼錯誤時，手動解鎖不會讓失敗次數歸零")
    func failuresSurviveManualUnlock() {
        var automation = Automation()
        automation.unlockAttemptFailed()
        automation.unlockAttemptFailed()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0) == false)
        automation.screenDidUnlock()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0) == false)
        automation.resetFailures()
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0))
    }

    @Test func successfulUnlockClearsFailures() {
        var automation = Automation()
        automation.unlockAttemptFailed()
        automation.unlockSucceeded()
        automation.unlockAttemptFailed()
        #expect(automation.isBlockedByFailures == false)
    }

    @Test func pauseBlocksLockAndUnlockUntilItEnds() {
        var automation = Automation()
        automation.pause(until: t0.addingTimeInterval(3600))
        #expect(automation.shouldLock(lockEnabled: true, screenLocked: false, at: t0) == false)
        #expect(automation.shouldAttemptUnlock(canUnlock: true, screenLocked: true, at: t0) == false)
        let later = t0.addingTimeInterval(3600)
        #expect(automation.shouldLock(lockEnabled: true, screenLocked: false, at: later))
    }

    @Test(arguments: [(false, false), (true, true)])
    func doesNotLockWhenDisabledOrAlreadyLocked(lockEnabled: Bool, screenLocked: Bool) {
        #expect(Automation().shouldLock(lockEnabled: lockEnabled, screenLocked: screenLocked, at: t0) == false)
    }
}
