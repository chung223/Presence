import SwiftUI
import UserNotifications

@main
struct PresenceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private var model: AppModel { appDelegate.model }
    /// 選單列圖示有沒有顯示。macOS 26 可以在「系統設定 › 選單列」關掉某個 App 的圖示：
    /// 沒有綁定這個值的話，圖示被關掉時 SwiftUI 會直接結束整個 App，自動鎖定也跟著停了（2026-10-17 發現）。
    /// 綁定之後圖示被關掉時 App 照常在背景執行；再打開 Presence 就會跳出主視窗。
    @State private var menuBarIconShown = !Demo.isSnapshotting

    init() {
        // 已經有 Presence 在跑：讓它打開主視窗，這個直接結束（示範模式和它並存，不接手）
        if !Demo.isActive, !AppInstance.resolveAtLaunch() { exit(0) }
        AppInstance.installTerminationHandler()
        ProcessInfo.processInfo.automaticTerminationSupportEnabled = false
    }

    /// 指定了 -PresenceInitialSection（截圖檢查用）也會打開主視窗。
    private var opensWindowAtLaunch: Bool {
        if Demo.isSnapshotting { return false }
        return appDelegate.wantsWindowAtLaunch || Demo.isActive
    }

    var body: some Scene {
        Window("Presence", id: "main") {
            MainView(model: model)
                .frame(minWidth: 760, minHeight: 560)
        }
        .defaultSize(width: 900, height: 640)
        // 還沒設定好就在啟動時打開主視窗，否則只待在選單列
        .defaultLaunchBehavior(opensWindowAtLaunch ? .presented : .suppressed)
        .commands { SectionCommands() }

        MenuBarExtra(isInserted: $menuBarIconShown) {
            MenuBarMenu(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = AppModel()

    /// 還沒設定好，或剛從上一份 Presence 接手、說好要回到某一頁（見 `AppInstance.requestWindowAfterHandoff`）。
    var wantsWindowAtLaunch: Bool {
        model.needsAttentionAtLaunch || UserDefaults.standard.string(forKey: "PresenceInitialSection") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !Demo.isSnapshotting { model.onWelcomeBack = { WelcomeBackPanel.shared.show($0) } }
        #if DEBUG
        if Demo.isActive {
            // 不登記登入項目、不檢查更新、不記錄啟動，免得動到正在執行的 Presence
            model.startDemo()
            if let folder = Demo.snapshotFolder {
                Task { await DemoSnapshot.run(model: model, folder: folder) }
            } else {
                NSApp.activate()
            }
            return
        }
        #endif
        UNUserNotificationCenter.current().delegate = self
        Notifier.registerButtons()
        // 另一份 Presence 被打開時，會請這裡打開主視窗
        DistributedNotificationCenter.default().addObserver(forName: AppInstance.showWindow, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NotificationCenter.default.post(name: AppInstance.showWindow, object: nil) }
        }
        model.start(afterUnexpectedExit: LaunchHistory.beginRun())
        _ = Updater.shared
        // 不叫到前面的話，launchd 開的那一份視窗會躲在別的視窗後面，看起來像 App 不見了
        if wantsWindowAtLaunch { NSApp.activate() }
        prepareLoginItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if Demo.isActive { return }
        LaunchHistory.endRun()
        model.link.sayGoodbye()
    }

    /// Presence 平常沒有開著的視窗：關掉主視窗、或收起雷射筆的透明視窗時都不能結束
    /// （2026-10-17 實測：雷射筆收起時被當成最後一個視窗關掉，整個 App 結束，自動鎖定也停了）。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 在 Finder 或 Spotlight 再打開一次 Presence：打開主視窗。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { NotificationCenter.default.post(name: AppInstance.showWindow, object: nil) }
        return true
    }

    private func prepareLoginItem() {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "PresenceUnregisterAgent") {
            // 使用者關掉「登入時自動啟動」：接手時已經取消註冊了（見 AppInstance.resolveAtLaunch）
        } else if defaults.bool(forKey: "PresenceReregisterAgent") {
            // 剛移到「應用程式」：用新的位置重新註冊，之後會由 launchd 啟動的 Presence 接手
            try? LoginItem.register()
        } else {
            LoginItem.migrateIfNeeded()
            // 從選單結束後又自己打開、或更新後重新開啟：交還給 launchd，意外結束時才會自動重開
            if LoginItem.isEnabled, !LoginItem.isRunningAsAgent, !defaults.bool(forKey: "PresenceTakeOver") {
                LoginItem.kickstart()
                // launchd 那份正常啟動的話會把這份結束；5 秒後還在，代表 launchd 的工作壞了（例如換過 App）
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(5))
                    LoginItem.repair()
                }
            }
        }
        model.refreshStatus()
    }

    // 選單列 App 幾乎不會在前景，仍要顯示通知
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    // 不要改寫成 async 版：系統從背景呼叫，會在主執行緒檢查時中止整個 App
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        let id = response.notification.request.identifier
        Task { @MainActor in handleNotification(action: action, id: id) }
        completionHandler()
    }

    /// 按鈕都是立即鎖定；點通知本身就打開主視窗。
    private func handleNotification(action: String, id: String) {
        if Notifier.Button(rawValue: action) != nil {
            model.lockNow()
        } else if action == UNNotificationDefaultActionIdentifier {
            if id == Notifier.ID.passwordChanged.rawValue { model.showsPasswordEntry = true }
            NotificationCenter.default.post(name: AppInstance.showWindow, object: nil)
        }
    }
}
