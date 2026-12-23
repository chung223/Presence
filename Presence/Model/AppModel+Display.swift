import Foundation
import PresenceCore
import PresenceLink

/// 給 Mac 畫面看的句子。`statusLine` 不能拿來改：它同時是傳給舊版手機的摘要和「捷徑」的回傳值。
extension AppModel {
    /// 狀態卡的大字。都用「你」來說，不出現裝置名稱與「所有裝置」。
    var headline: String {
        switch status {
        case .near: String(localized: "你在附近")
        case .leaving(let remaining):
            // 時間到了還沒收到足夠的訊號：不要停在 0 秒
            remaining > 0
                ? String(localized: "你離開了，\(Int(remaining.rounded(.up))) 秒後鎖定")
                : String(localized: "你離開了，確認中")
        case .away(.weakSignal): String(localized: "你不在附近")
        case .away(.signalLost): String(localized: "收不到手機的訊號")
        case .paused(let until): String(localized: "已暫停到 \(Self.clock(until))")
        case .lockPending(userActive: false):
            if let seconds = secondsUntilLock {
                String(localized: "\(Int(seconds.rounded(.up))) 秒後鎖定，動一下就取消")
            } else {
                status.title
            }
        case .bluetoothUnavailable where bluetooth.availability == .poweredOff: String(localized: "藍牙沒有打開")
        default: status.title
        }
    }

    /// 大字下面那一行；不用再補充時是 nil。
    var subheadline: String? {
        switch status {
        case .needsDevice: return String(localized: "選你的手機或手錶，離開時就會自動鎖定")
        case .bluetoothUnavailable:
            // 暫停中、情境符合或自動鎖定關著時不會鎖，不要嚇人
            if let until = automation.pausedUntil, isPaused { return String(localized: "已暫停到 \(Self.clock(until))") }
            return locksNow ? String(localized: "收不到手機，過一會兒會自動鎖定") : nil
        case .paused, .presenting: return String(localized: "期間不自動鎖定，也不自動解鎖")
        case .leaving: return String(localized: "走回來就取消")
        case .suspended, .lockPending: return nil
        case .waiting, .near, .away: return everydaySummary
        }
    }

    /// 平常那一句，照開關只說有做的事。
    private var everydaySummary: String {
        switch (preferences.lockEnabled, preferences.unlockEnabled) {
        case (true, true): String(localized: "離開自動鎖定，回來自動解鎖")
        case (true, false): String(localized: "離開自動鎖定")
        case (false, true): String(localized: "回來自動解鎖")
        case (false, false): String(localized: "自動鎖定與解鎖都關著")
        }
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// 「剛才沒自動解鎖：iPhone 沒連上」；沒有要說的是 nil。
    var missedUnlockText: String? {
        // 那時候還沒允許、現在已經允許了：不要再催一次
        if missedUnlock == .noAccessibility, accessibilityGranted { return nil }
        return missedUnlock.flatMap(Self.reason).map { String(localized: "剛才沒自動解鎖：\($0)") }
    }

    private static func reason(_ blocker: UnlockBlocker) -> String? {
        switch blocker {
        case .phoneNotConnected: String(localized: "iPhone 沒連上")
        case .phoneNoResponse: String(localized: "iPhone 沒有回應")
        case .lockedByYou: String(localized: "你自己鎖的，離開 30 秒以上才會自動解鎖")
        case .noAccessibility: String(localized: "還沒允許輔助使用")
        case .noPassword: String(localized: "還沒設定登入密碼")
        case .passwordUnreadable: String(localized: "讀不到存好的密碼")
        case .weakSignal: String(localized: "訊號太弱")
        case .displayDidNotWake: String(localized: "螢幕沒有亮起")
        case .typingFailed: String(localized: "輸入密碼後沒有解開")
        case .stoppedAfterFailures: String(localized: "連續失敗，已經停止")
        case .turnedOff, .paused, .suspended, .displayAsleep, .justTried, .userTyping: nil
        }
    }
}

extension WelcomeBack {
    /// 不放人名與裝置名稱：分享螢幕時才不會露出來。
    var text: String {
        switch self {
        case .away(let duration): String(localized: "離開 \(AppModel.describe(duration))")
        case .someoneUnlocked: String(localized: "離開時有人解鎖過")
        case .lowBattery(let level): String(localized: "剩 \(level)%，沒接電源")
        case .phoneNotConnected: String(localized: "iPhone 沒連上")
        }
    }

    var symbol: String {
        switch self {
        case .away: "lock.open.fill"
        case .someoneUnlocked: "person.fill.questionmark"
        case .lowBattery: "battery.25percent"
        case .phoneNotConnected: "iphone.slash"
        }
    }
}

extension UnlockTrace {
    /// 展開紀錄時一行一關，例如「螢幕亮起」「0.3 秒」。時間從判定你回來算起。
    var lines: [(title: String, time: String)] {
        steps.map { step, milliseconds in
            (Self.title(step), String(localized: "\((Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))) 秒"))
        }
    }

    private static func title(_ step: Step) -> String {
        switch step {
        case .displayOn: String(localized: "螢幕亮起")
        case .watchStarted: String(localized: "開始找 Apple Watch")
        case .watchEnded: String(localized: "Apple Watch 沒有解開")
        case .phoneAnswered: String(localized: "iPhone 有回應")
        case .typingStarted: String(localized: "開始輸入密碼")
        case .unlocked: String(localized: "解開")
        }
    }
}
