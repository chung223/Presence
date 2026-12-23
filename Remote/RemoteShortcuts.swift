import AppIntents
import PresenceLink

/// App 裡真正執行動作的地方（小工具擴充裡的版本見 MacIntents.swift）。
@MainActor
func runMacCommand(_ command: LinkCommand) async throws -> LinkStatus {
    try checked(await RemoteModel.shared.perform(command, quiet: true))
}

private func checked(_ result: Result<LinkStatus, LinkCentral.Failure>) throws -> LinkStatus {
    switch result {
    case .success(let status):
        if let refusal = status.refusalMessage { throw RemoteIntentError(message: refusal) }
        return status
    case .failure(let failure): throw RemoteIntentError(message: failure.message)
    }
}

/// 控制中心、小工具、捷徑的「鎖定」：Mac 真的鎖上才算成功，回傳 Mac 的名稱。
/// 控制中心不一定會顯示這裡丟出的錯誤，所以沒鎖上時 `RemoteModel.lock` 另外會發一則通知。
@MainActor
func lockMacAndConfirm() async throws -> String {
    switch await RemoteModel.shared.lock() {
    case .locked: return RemoteModel.shared.macName
    case .failed(let failure): throw RemoteIntentError(message: failure.message)
    // 等到一半換了配對
    case .idle, .sending, .searching, .confirming: throw RemoteIntentError(message: LockCardState.Failure.unsure.message)
    }
}

/// 翻頁的「捷徑」動作與鎖定畫面的翻頁按鈕：要 Presence Pro。
@MainActor
func runPresenterCommand(_ command: LinkCommand) async throws {
    guard await ProStore.shared.checkPro() else {
        throw RemoteIntentError(message: String(localized: "簡報遙控是 Presence Pro 的功能，請打開 Presence Remote 升級"))
    }
    // nil 是斷線中已經有一筆在等，連回來會照做：不算失敗
    guard let result = await RemoteModel.shared.turn(command) else { return }
    do {
        _ = try checked(result)
    } catch {
        RemoteModel.shared.markPresenterTurnFailed()
        throw error
    }
}

/// 鎖定畫面的「結束簡報」：同時結束即時動態。
@MainActor
func finishPresentation() async throws {
    if let error = await RemoteModel.shared.setPresentation(false) { throw RemoteIntentError(message: error) }
}

struct RemoteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: LockMacIntent(),
                    // Siri 的句子與動作說明不能出現「Mac」（App Store Connect 錯誤 90626），用「電腦」
                    phrases: ["用 \(.applicationName) 鎖定電腦", "\(.applicationName) 鎖定"],
                    shortTitle: "鎖定 Mac", systemImageName: "lock.fill")
        AppShortcut(intent: PauseMacIntent(), phrases: ["用 \(.applicationName) 暫停"],
                    shortTitle: "暫停", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeMacIntent(), phrases: ["用 \(.applicationName) 恢復"],
                    shortTitle: "恢復", systemImageName: "play.circle")
        AppShortcut(intent: MacStatusIntent(), phrases: ["\(.applicationName) 狀態"],
                    shortTitle: "Mac 狀態", systemImageName: "laptopcomputer")
    }
}
