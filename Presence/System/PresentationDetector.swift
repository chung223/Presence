import AppKit
import IOKit.pwr_mgt

/// 偵測有沒有簡報正在播放：Keynote、PowerPoint、Folium 播放時會要求螢幕保持亮著。
///
/// 2026-10-15 實測：Keynote 播放時有「PreventUserIdleDisplaySleep named: Displaying Keynote slideshow」，
/// 編輯時沒有。預覽程式的幻燈片秀沒有提出要求，只有全螢幕視窗，和一般全螢幕分不出來，所以不偵測。
/// 也不看瀏覽器：看 YouTube 會提出同樣的要求，算進來的話，全螢幕看影片時離開座位也不會鎖。
///
/// 查一次「每個程式要求了什麼」要二十幾毫秒，在主執行緒每兩秒做一次會讓動畫頓一下，所以整段在背景做，
/// 而且先看總計：整台 Mac 沒有任何程式要求螢幕亮著，就不用往下查。
nonisolated enum PresentationDetector {
    static let apps: Set<String> = PresenterKeys.keynote.union([PresenterKeys.powerPoint, "com.chung.folium"])

    private static let displayAssertions: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]

    /// 正在播放簡報的 App 名稱；沒有是 nil。
    @concurrent static func presentingAppInBackground() async -> String? {
        guard mayBePresenting() else { return nil }
        return presentingApp()
    }

    /// 便宜的檢查（約 0.1 毫秒）：false 就一定沒有在播。查不到時回 true，照樣往下查。
    static func mayBePresenting() -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&raw) == kIOReturnSuccess,
              let totals = raw?.takeRetainedValue() as? [String: NSNumber] else { return true }
        guard displayAssertions.contains(where: { (totals[$0]?.intValue ?? 0) != 0 }) else { return false }
        // 看影片、開會也會讓螢幕保持亮著；沒有開任何簡報程式就不用查是誰
        return apps.contains { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
    }

    static func presentingApp() -> String? {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return nil }
        for (pid, assertions) in byProcess {
            let keepsDisplayOn = assertions.contains {
                ($0[kIOPMAssertionTypeKey as String] as? String).map(displayAssertions.contains) == true
            }
            guard keepsDisplayOn, let app = NSRunningApplication(processIdentifier: pid.int32Value),
                  let id = app.bundleIdentifier, apps.contains(id) else { continue }
            return app.localizedName ?? id
        }
        return nil
    }
}
