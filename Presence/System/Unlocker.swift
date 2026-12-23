import AppKit
import os
import PresenceCore

/// 用模擬鍵盤輸入密碼來解鎖。流程在 macOS 26.7 驗證過（見 docs/macos26-findings.md）：
/// 喚醒螢幕 → 等螢幕亮滿 0.5 秒 → 打密碼 → 按 Enter（keycode 52）。
///
/// 防止密碼打進別的視窗：每送一段字元前、按 Enter 前，都確認仍是鎖定且前景是 loginwindow。
/// 每段之間會停一下讓系統處理完事件、更新前景 App，檢查才有意義。
/// 只要使用者在這期間用 Touch ID 或 Apple Watch 解鎖，就立刻停止，也不會按 Enter。
enum Unlocker {
    enum Outcome: Equatable {
        case unlocked
        case notLocked
        case noAccessibility
        case displayDidNotWake
        /// 打第一段字之前就停了，一個字都沒送出。
        case stoppedBeforeTyping(StopReason)
        /// 打到一半停了。`leftText` 是已經送出一些字、但沒按 Enter：還鎖著的話，那些字可能留在密碼欄。
        case interrupted(leftText: Bool)
        /// 打完密碼仍是鎖定
        case stillLocked
    }

    enum StopReason: Equatable {
        /// 你自己在打密碼。
        case userIsTyping
        /// 系統正在用 Apple Watch 解鎖，密碼欄是藏起來的。
        case watchIsUnlocking
        /// 等待期間被取消了（手動鎖定、暫停、離開）。
        case cancelled
    }

    /// - Parameters:
    ///   - displayAwakeFor: 螢幕已經亮了幾秒；不知道是 nil。
    ///   - stopReason: 打第一段字之前問一次，有原因就不打。
    ///   - hasStrayKey: 你剛剛只按了一下鍵，那個字可能留在密碼欄。打密碼前先刪掉它。
    ///   - willType: 要開始打字了。
    ///   - didType: 打字結束或中斷了。模擬的按鍵也會算進系統的按鍵次數，呼叫端要扣掉。
    static func unlock(with password: String, displayAwakeFor: () -> TimeInterval?, stopReason: () -> StopReason?,
                       hasStrayKey: () -> Bool, willType: () -> Void, didType: () -> Void) async -> Outcome {
        guard ScreenSession.queryLocked() == true else { return .notLocked }
        guard AXIsProcessTrusted() else { return .noAccessibility }

        let hadScreensaver = dismissScreensaver()
        if hadScreensaver { try? await Task.sleep(for: .seconds(1)) }

        // 鎖定約 5 秒後系統會自己關螢幕，螢幕關著時打字無效，所以一律先喚醒
        // 螢幕剛暗、系統還沒通知時，「已經亮了幾秒」是上一次的，不能信
        let wasAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        ScreenControl.wakeDisplay()
        let awake = await waitUntil(timeout: 3) { CGDisplayIsAsleep(CGMainDisplayID()) == 0 }
        guard awake else { return .displayDidNotWake }
        // 密碼欄在螢幕亮起後一下子才準備好。前面等手錶、等 iPhone 時多半已經亮很久了，就不再多等
        let settle = WatchUnlockWait.settleDelay(displayAwakeFor: wasAsleep ? nil : displayAwakeFor())
        if settle > 0 { try? await Task.sleep(for: .seconds(settle)) }
        // 等的時候螢幕又暗了（例如按了關螢幕）：這時打字會漏字，多半只換來一次失敗
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return .displayDidNotWake }

        // 使用者已經在自己輸入密碼：不要插進去打亂，也不算失敗
        if CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < 0.4 {
            return .stoppedBeforeTyping(.userIsTyping)
        }
        if let reason = stopReason() { return .stoppedBeforeTyping(reason) }

        willType()
        let interruption = await type(password, clearingStrayKey: hasStrayKey())
        didType()
        if let interruption { return interruption }
        let unlocked = await waitUntil(timeout: 5) { ScreenSession.queryLocked() == false }
        logger.notice("typed password, screensaver \(hadScreensaver), unlocked \(unlocked)")
        return unlocked ? .unlocked : .stillLocked
    }

    private static let logger = Logger(subsystem: "com.chung.presence", category: "unlock")

    /// 螢幕保護程式在跑時，鎖定畫面在它後面。不能送 Esc（macOS 26 會直接關螢幕），改成結束它。
    @discardableResult
    static func dismissScreensaver() -> Bool {
        guard let saver = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenSaver.Engine").first else {
            return false
        }
        saver.terminate()
        return true
    }

    static func isSafeToType() -> Bool {
        ScreenSession.queryLocked() == true && ScreenSession.loginWindowIsFrontmost
    }

    /// 每段最多 20 個 UTF-16 字元（單一鍵盤事件的上限）。中途停下來就回傳停在哪裡，nil 表示全部送出了。
    private static func type(_ text: String, clearingStrayKey: Bool) async -> Outcome? {
        let source = CGEventSource(stateID: .hidSystemState)
        func post(_ event: CGEvent?) {
            guard let event else { return }
            event.flags = []   // 不要沿用還按著的修飾鍵，否則字元可能變成快捷鍵
            event.post(tap: .cghidEventTap)
        }

        if clearingStrayKey {
            guard isSafeToType() else { return .interrupted(leftText: false) }
            post(CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true))   // Delete
            post(CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false))
            try? await Task.sleep(for: .milliseconds(40))
        }

        let units = Array(text.utf16)
        for start in stride(from: 0, to: units.count, by: 20) {
            guard isSafeToType() else { return .interrupted(leftText: start > 0) }
            var chunk = Array(units[start..<min(start + 20, units.count)])
            let down = CGEvent(keyboardEventSource: source, virtualKey: 49, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            post(down)
            post(CGEvent(keyboardEventSource: source, virtualKey: 49, keyDown: false))
            try? await Task.sleep(for: .milliseconds(40))
        }
        // Enter 最危險（會把字送出去），送之前多等一下再確認一次
        try? await Task.sleep(for: .milliseconds(80))
        guard isSafeToType() else { return .interrupted(leftText: true) }
        post(CGEvent(keyboardEventSource: source, virtualKey: 52, keyDown: true))
        post(CGEvent(keyboardEventSource: source, virtualKey: 52, keyDown: false))
        return nil
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }
}
