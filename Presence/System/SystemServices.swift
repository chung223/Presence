import AppKit
import ServiceManagement
import UserNotifications

/// 鎖定或解鎖時執行使用者自己的腳本：
/// ~/Library/Application Scripts/com.chung.presence/event <事件> [RSSI]
/// 事件名稱沿用 BLEUnlock：away、lost、unlocked、intruded。
enum EventScript {
    enum Event: String {
        case away, lost, unlocked, intruded
    }

    static var directory: URL? {
        try? FileManager.default.url(for: .applicationScriptsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }

    static var url: URL? { directory?.appendingPathComponent("event") }

    static var isInstalled: Bool {
        guard let url else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    @discardableResult
    static func run(_ event: Event, rssi: Int?) -> Bool {
        guard !Demo.isActive, let url, isInstalled else { return false }
        let process = Process()
        process.executableURL = url
        process.arguments = [event.rawValue] + (rssi.map { [String($0)] } ?? [])
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}

/// 登入時啟動，而且意外結束（當機、被系統結束）時由 launchd 自動重新開啟；從選單結束則不會。
///
/// 用 App 內附的 LaunchAgent（Contents/Library/LaunchAgents）而不是一般的登入項目：
/// 登入項目只在登入時開一次，Presence 在睡眠時被系統結束就不會再回來。
enum LoginItem {
    static let agentLabel = "com.chung.presence.agent"
    private static var agent: SMAppService { SMAppService.agent(plistName: "\(agentLabel).plist") }

    static var status: SMAppService.Status { agent.status }

    static var isEnabled: Bool { status == .enabled }

    /// 目前這個程序是不是 launchd 依 LaunchAgent 啟動的。
    static var isRunningAsAgent: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == agentLabel
    }

    /// 註冊後 launchd 會立刻啟動一個新的 Presence，由它接手（見 `AppInstance`）。
    static func register() throws {
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        try agent.register()
    }

    /// 注意：取消註冊會連同 launchd 啟動的那個程序一起結束。
    static func unregister() throws {
        try agent.unregister()
    }

    /// 0.1 版用的是一般登入項目，改成 LaunchAgent。只在「應用程式」資料夾裡做，
    /// 否則 launchd 會記住外接硬碟或「下載」裡的位置。
    static func migrateIfNeeded() {
        guard InstallLocation.isInApplications, SMAppService.mainApp.status == .enabled else { return }
        try? SMAppService.mainApp.unregister()
        try? agent.register()
    }

    /// 已註冊但沒在跑（例如使用者從選單結束後又自己打開）：請 launchd 啟動，讓它接手。
    @discardableResult
    static func kickstart() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "gui/\(getuid())/\(agentLabel)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// 換過 App 之後（自己拖新版進來、或 Sparkle 更新），背景項目管理會把登記作廢，launchd 卻還指著
    /// 舊的程式，一直啟動失敗（2026-10-14 實測：invalidateLaunchItem 之後 spawn scheduled、
    /// 「Could not find and/or execute program」）。重新登記也只會沿用舊的那筆，
    /// 要先把 launchd 的工作移除。重新登記後 launchd 會啟動新的那份，由它接手。
    static func repair() {
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(getuid())/\(agentLabel)"]
        bootout.standardOutput = FileHandle.nullDevice
        bootout.standardError = FileHandle.nullDevice
        try? bootout.run()
        bootout.waitUntilExit()
        try? agent.unregister()
        try? agent.register()
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

enum Accessibility {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 請系統顯示權限對話框（只會在還沒授權時出現）。
    static func request() {
        if Demo.isActive { return }
        let key = "AXTrustedCheckOptionPrompt" // kAXTrustedCheckOptionPrompt 是全域變數，Swift 6 不允許直接取用
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private static let promptedKey = "accessibility.prompted"

    /// 舊版升上來的：以前的版本已經請系統問過輔助使用權限，系統不會再跳窗，但這個「問過了」的旗標是新加的、還是空的，
    /// 第一次按「允許…」只會呼叫 request、看起來像按了沒反應。所以不是全新安裝就當成問過，按鈕直接打開系統設定。
    ///
    /// 判斷方式：App 啟動、還沒存任何偏好設定前，看 UserDefaults 裡有沒有舊版存的偏好設定（`preferences.v1`）。
    /// 全新安裝在這個時間點一定沒有（第一次存是在這之後）；只要開過任何一版的 Presence 就一定有。
    /// 旗標已經有值（新版開過）就不動。在 `AppModel.init` 載入偏好設定之前呼叫。
    static func adoptEarlierInstall() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: promptedKey) == nil else { return }
        defaults.set(defaults.data(forKey: PreferencesStore.key) != nil, forKey: promptedKey)
    }

    /// 打開需要輔助使用的功能時呼叫：還沒問過就請系統詢問，問過就不再吵（系統只會問一次）。
    static func requestIfNeeded() {
        guard !Demo.isActive, !isTrusted, !UserDefaults.standard.bool(forKey: promptedKey) else { return }
        UserDefaults.standard.set(true, forKey: promptedKey)
        request()
    }

    /// 「允許…」按鈕：第一次請系統詢問；系統已經問過（再按一次）就直接打開系統設定。
    static func allow() {
        if Demo.isActive { return }
        let prompted = UserDefaults.standard.bool(forKey: promptedKey)
        UserDefaults.standard.set(true, forKey: promptedKey)
        // 一律先向系統登記：沒問過的會跳系統的詢問，問過的不會再跳，但系統設定的清單裡會有 Presence（不用自己按「+」）
        request()
        if prompted { openSettings() }
    }
}

enum BluetoothSettings {
    /// 沒有藍牙權限時：隱私權裡允許 Presence 用藍牙的那一頁。
    static func open() { open("x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") }

    /// 藍牙關著時：打開藍牙的那一頁。
    static func openSwitch() { open("x-apple.systempreferences:com.apple.BluetoothSettings") }

    private static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}

/// Mac 上的通知。每一種用固定的編號：同一種只留最新一則，不會一直堆。
enum Notifier {
    enum ID: String {
        /// 自動鎖定的原因，顯示在鎖定畫面，解鎖就收掉。
        case locked = "presence.locked"
        /// 快要鎖定了，動一下可以取消。
        case lockWarning = "presence.lock-warning"
        /// 送出鎖定，但沒有真的鎖上。
        case lockFailed = "presence.lock-failed"
        /// 這次沒有自動解鎖的原因，顯示在鎖定畫面，解鎖就收掉。
        case unlockProblem = "presence.unlock-problem"
        /// 登入密碼改過了，要重新輸入。點了打開輸入密碼的視窗。
        case passwordChanged = "presence.password-changed"
        /// 你不在時有人解鎖。不自動收掉，一定要讓人看到。
        case unlockedWhileAway = "presence.unlocked-while-away"
        case sitting = "presence.sitting"
    }

    /// 通知上的按鈕，按了都是立即鎖定，只差在字。
    enum Button: String, CaseIterable {
        case lockNow = "presence.action.lock-now"
        case lockAgain = "presence.action.lock-again"

        var title: String {
            switch self {
            case .lockNow: String(localized: "立即鎖定")
            case .lockAgain: String(localized: "再鎖一次")
            }
        }

        /// 每種按鈕各一個分類，編號跟按鈕相同。
        var category: UNNotificationCategory {
            UNNotificationCategory(identifier: rawValue, actions: [UNNotificationAction(identifier: rawValue, title: title)],
                                   intentIdentifiers: [])
        }
    }

    /// App 啟動時呼叫一次，按鈕才會出現。
    static func registerButtons() {
        UNUserNotificationCenter.current().setNotificationCategories(Set(Button.allCases.map(\.category)))
    }

    static func requestAuthorization() async -> Bool {
        if Demo.isActive { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        if Demo.isActive { return .authorized }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    static func post(_ id: ID, title: String = "Presence", _ body: String, button: Button? = nil) {
        if Demo.isActive { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let button { content.categoryIdentifier = button.rawValue }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id.rawValue, content: content, trigger: nil))
    }

    static func remove(_ id: ID) {
        if Demo.isActive { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.rawValue])
    }
}
