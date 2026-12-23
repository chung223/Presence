import AppKit
import PresenceCore
import PresenceLink
import SwiftUI

/// 總覽由上到下：現在怎樣（狀態卡）、有事要處理才出現的提醒、今天的重點、最近的事件、訊號圖。
struct OverviewView: View {
    let model: AppModel
    @Binding var selection: MainView.Section?
    /// 斷線滿 10 秒才算沒連上：重新連線常要一兩秒，不要一閃一閃。
    @State private var companionMissing = false
    @State private var showingPairing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.isSettingUp, !SetupGuide.isRepair(model) {
                    SetupGuide(model: model, selection: $selection)
                        .transition(.appear)
                    LegacyAppRow(model: model)
                } else if model.setupJustFinished {
                    SetupFinishedCard { model.dismissSetupFinished() }
                        .transition(.appear)
                } else {
                    StatusCard(model: model, selection: $selection)
                    OverviewNotices(model: model, companionMissing: companionMissing, showingPairing: $showingPairing,
                                    selection: $selection)
                    FactsRow(model: model)
                    RecentEvents(log: model.log, selection: $selection)
                    SignalChartCard(model: model)
                }
            }
            .padding(24)
            .animation(Motion.state, value: model.isSettingUp)
            .animation(Motion.state, value: model.setupJustFinished)
            // 提醒出現或消失時，下面的內容滑過去，不要跳
            .animation(Motion.state, value: model.lockFailed)
            .animation(Motion.state, value: model.lockAdjustment)
            .animation(Motion.state, value: model.missedUnlock)
            .animation(Motion.state, value: model.pendingSetup)
            .animation(Motion.state, value: model.automation.isBlockedByFailures)
            .animation(Motion.state, value: companionMissing)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("總覽")
        // 掛在這裡而不是提醒列上：一配對好提醒就消失，視窗也會跟著被關掉，看不到「配對好了」
        .sheet(isPresented: $showingPairing) { PairingSheet(model: model) }
        // 掛在一直都在的畫面上：提醒平常是空的，掛在那裡不會執行
        .task(id: model.link.isMissingCompanion) {
            guard model.link.isMissingCompanion else { return companionMissing = false }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { companionMissing = true }
        }
        .onChange(of: model.setupJustFinished && hasProblem, initial: true) { _, isHidingProblem in
            if isHidingProblem { model.dismissSetupFinished() }
        }
    }

    /// 照「走開試試看」試了卻沒鎖上、沒解開：原因寫在提醒裡，不要讓「好了」一直蓋著。
    private var hasProblem: Bool {
        model.lockFailed || model.automation.isBlockedByFailures
            || (model.missedUnlockText != nil && model.missedUnlock != .lockedByYou)
    }
}

// MARK: - 提醒

/// 狀態卡下面的提醒，有事要處理才出現。平常一列都沒有，也不佔位置（所以不包 `VStack`）。
private struct OverviewNotices: View {
    let model: AppModel
    let companionMissing: Bool
    @Binding var showingPairing: Bool
    @Binding var selection: MainView.Section?

    var body: some View {
        Group {
            if model.lockFailed {
                NoticeRow(symbol: "exclamationmark.lock.fill", tint: Palette.error, title: String(localized: "Mac 沒有鎖上")) {
                    Button("再鎖一次") { model.lockNow() }
                }
                .transition(.appear)
            }
            if let adjustment = model.lockAdjustment {
                LockAdjustmentRow(model: model, adjustment: adjustment)
                    .transition(.appear)
            }
            UnlockNotices(model: model)
            CompanionNotice(model: model, isMissing: companionMissing, showingPairing: $showingPairing, selection: $selection)
            LegacyAppRow(model: model)
            LocationRow(model: model)
            LoginItemRow(model: model)
        }
    }
}

/// 「剛才你還在座位上嗎？」按了之後原地變成「已調遠一點」，可以復原。
private struct LockAdjustmentRow: View {
    let model: AppModel
    let adjustment: AppModel.LockAdjustment

    var body: some View {
        Group {
            switch adjustment {
            case .asking(let suggestion):
                NoticeRow(symbol: "questionmark", tint: Palette.accent, title: String(localized: "剛才你還在座位上嗎？")) {
                    Button(waitsLonger(suggestion) ? String(localized: "對，多等一下") : String(localized: "對，調遠一點")) { model.acceptLockAdjustment() }
                    Button("沒事") { model.dismissLockAdjustment() }
                }
            case .applied(let suggestion):
                NoticeRow(symbol: "checkmark", tint: Palette.near,
                          title: waitsLonger(suggestion) ? String(localized: "之後會多等一下再鎖") : String(localized: "已調遠一點")) {
                    Button("復原") { model.undoLockAdjustment() }
                    CloseButton(title: "收起") { model.dismissLockAdjustment() }
                }
            }
        }
        // 看過就好，下次打開不用再看到
        .onDisappear {
            if case .applied = model.lockAdjustment { model.dismissLockAdjustment() }
        }
    }

    private func waitsLonger(_ suggestion: LockCorrection.Suggestion) -> Bool {
        if case .signalTimeout = suggestion { return true }
        return false
    }
}

/// 回來時不會自動解鎖的原因：已經停用、少了權限或密碼，或剛才那一次沒解成。一次只說一件。
private struct UnlockNotices: View {
    let model: AppModel

    var body: some View {
        Group {
            if model.automation.isBlockedByFailures {
                NoticeRow(symbol: "key.slash", tint: Palette.error, title: String(localized: "自動解鎖已停止"),
                          detail: String(localized: "改過登入密碼的話，請重新輸入")) {
                    Button("重新輸入密碼…") { model.showsPasswordEntry = true }
                    Button("恢復自動解鎖") { model.resumeAutoUnlock() }
                }
                .transition(.appear)
            } else if model.pendingSetup.contains(.accessibility) {
                NoticeRow(symbol: "hand.raised", tint: Palette.warn, title: String(localized: "回來時還不會自動解鎖"),
                          detail: String(localized: "要先允許輔助使用，才能幫你輸入密碼")) {
                    Button("允許…") { Accessibility.allow() }
                }
                .transition(.appear)
            } else if model.pendingSetup.contains(.password) {
                NoticeRow(symbol: "key", tint: Palette.warn, title: String(localized: "回來時還不會自動解鎖"),
                          detail: String(localized: "還沒設定登入密碼")) {
                    Button("設定密碼…") { model.showsPasswordEntry = true }
                }
                .transition(.appear)
            } else if let text = model.missedUnlockText {
                NoticeRow(symbol: "lock.open.trianglebadge.exclamationmark", tint: Palette.warn, title: text) {
                    switch model.missedUnlock {
                    case .noAccessibility: Button("允許…") { Accessibility.allow() }
                    case .noPassword, .passwordUnreadable: Button("設定密碼…") { model.showsPasswordEntry = true }
                    default: EmptyView()
                    }
                }
                .transition(.appear)
            }
        }
    }
}

/// 解鎖前要先問 iPhone，但現在問不到，或還沒有 iPhone 可以問。都好的時候不出現。
private struct CompanionNotice: View {
    let model: AppModel
    let isMissing: Bool
    @Binding var showingPairing: Bool
    @Binding var selection: MainView.Section?
    @AppStorage("overview.hidesPairingTip") private var hidesPairingTip = false

    var body: some View {
        let p = model.preferences
        Group {
            if p.unlockEnabled, p.unlockMode == .typePassword, model.hasDevices {
                if model.link.devices.isEmpty {
                    if !hidesPairingTip {
                        NoticeRow(symbol: "iphone.gen3", tint: Palette.accent, title: String(localized: "解鎖前先問你的 iPhone，比較安全")) {
                            Button("配對 iPhone") { showingPairing = true }
                            CloseButton(title: "不要再提醒") { hidesPairingTip = true }
                        }
                        .transition(.appear)
                    }
                } else if !p.requireCompanionConfirmation {
                    NoticeRow(symbol: "iphone.gen3", tint: .secondary, title: String(localized: "解鎖前不會先問 iPhone")) {
                        // iPhone 現在連著才一鍵打開；沒連著（藍牙關、iPhone 不在身邊）時打開，
                        // 自動解鎖會一直等不到回應而失敗，改到「鎖定與解鎖」頁看清楚再決定
                        if model.link.connected.isEmpty {
                            Button("設定…") { selection = .lockUnlock }
                        } else {
                            Button("打開") { model.preferences.requireCompanionConfirmation = true }
                        }
                    }
                    .transition(.appear)
                } else if isMissing, model.bluetooth.availability != .poweredOff, model.missedUnlock != .phoneNotConnected {
                    // 藍牙關著、或上面剛說過同一件事時，不再說一次
                    NoticeRow(symbol: "iphone.slash", tint: Palette.warn, title: String(localized: "iPhone 沒連上"),
                              detail: String(localized: "回來時要用 Apple Watch、Touch ID 或密碼解鎖")) {}
                        .transition(.appear)
                }
            }
        }
        .animation(Motion.state, value: hidesPairingTip)
        .animation(Motion.state, value: p.requireCompanionConfirmation)
    }
}

private struct LegacyAppRow: View {
    let model: AppModel

    var body: some View {
        if model.legacyAppRunning {
            NoticeRow(symbol: "exclamationmark.triangle", tint: Palette.warn, title: String(localized: "舊版 BLEUnlock 還開著"),
                      detail: String(localized: "兩個一起開會互相干擾，請先在舊版關掉「登入時啟動」")) {
                Button("結束舊版") { model.quitLegacyApp() }
            }
            .transition(.appear)
        }
    }
}

private struct LocationRow: View {
    let model: AppModel

    var body: some View {
        if model.pendingSetup.contains(.location) {
            NoticeRow(symbol: "folder", tint: Palette.warn, title: String(localized: "把 Presence 移到「應用程式」資料夾"),
                      detail: String(localized: "放在別的地方，Mac 睡眠後可能會被關掉")) {
                MoveToApplicationsButton(model: model)
                CloseButton(title: "不要再提醒") { model.dismissedLocationReminder = true }
            }
            .transition(.appear)
        }
    }
}

/// 移過去並重新開啟；失敗時按鈕下面寫原因。
struct MoveToApplicationsButton: View {
    let model: AppModel
    @State private var isMoving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("移過去並重新開啟") {
                isMoving = true
                Task {
                    error = await model.moveToApplications()
                    isMoving = false
                }
            }
            .disabled(isMoving)
            if let error {
                Text(error).font(.callout).foregroundStyle(Palette.error)
            }
        }
    }
}

/// 早就在用的人只會看到這一句，回答一次就不再問。
private struct LoginItemRow: View {
    let model: AppModel
    @State private var error: String?

    var body: some View {
        if model.pendingSetup.contains(.loginItem) {
            Group {
                if model.loginItemNeedsApproval {
                    NoticeRow(symbol: "power", tint: Palette.warn, title: String(localized: "重開機後要自動開始嗎？"),
                              detail: String(localized: "還要在系統設定打開 Presence")) {
                        Button("打開登入項目設定") { LoginItem.openSettings(returningTo: .overview) }
                        Button("不用") { model.declineLoginItem() }
                    }
                } else {
                    NoticeRow(symbol: "power", tint: Palette.accent, title: String(localized: "重開機後要自動開始嗎？"), detail: error) {
                        Button("要") { error = model.setLaunchAtLogin(true, returningTo: .overview) }
                        Button("不用") { model.declineLoginItem() }
                    }
                }
            }
            .transition(.appear)
        }
    }
}

// MARK: - 今天的重點

private struct FactsRow: View {
    let model: AppModel

    var body: some View {
        // 過了午夜，「上次鎖定」要從時刻變成「昨天」
        TimelineView(.everyMinute) { _ in facts }
            .padding(.vertical, 14)
            .overviewCard()
    }

    private var facts: some View {
        let entries = model.log.entries
        return HStack(spacing: 0) {
            Fact(symbol: "lock.fill", tint: Palette.leaving, value: Self.time(of: entries.last { $0.kind == .locked }), title: "上次鎖定")
            divider
            Fact(symbol: "lock.open.fill", tint: Palette.near, value: Self.time(of: entries.last { $0.kind.isUnlock }), title: "上次解鎖")
            divider
            DeskFact(model: model)
            // 沒有配對的人不需要這一格，提醒列會說可以配對
            if !model.link.devices.isEmpty {
                let isConnected = !model.link.connected.isEmpty
                divider
                Fact(symbol: isConnected ? "iphone.gen3" : "iphone.slash", tint: isConnected ? Palette.near : .secondary,
                     value: isConnected ? String(localized: "已連上") : String(localized: "沒連上"), title: "iPhone")
            }
        }
    }

    private var divider: some View {
        Divider().frame(height: 32)
    }

    /// 今天的寫時刻，昨天的寫「昨天」，更早的寫日期。
    private static func time(of entry: EventLog.Entry?) -> String {
        guard let date = entry?.date else { return "—" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return String(localized: "昨天") }
        return date.formatted(.dateTime.month().day())
    }
}

/// 在座時間會一直變，自己一個畫面，才不會讓整排每秒重算。
private struct DeskFact: View {
    let model: AppModel

    var body: some View {
        Fact(symbol: "chair", tint: Palette.accent,
             value: DeskTimeView.format(model.deskTime.total(on: model.now, calendar: .current, now: model.now)), title: "今天在座")
    }
}

private struct Fact: View {
    let symbol: String
    let tint: Color
    let value: String
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .foregroundStyle(tint)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(value)
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 最近事件

private struct RecentEvents: View {
    let log: EventLog
    @Binding var selection: MainView.Section?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近的事件").font(.headline)
                Spacer()
                Button("查看全部") { selection = .history }
                    .buttonStyle(.textLink)
            }
            // 上次鎖定、解鎖已經在上面了，這裡看最近三件就好
            let recent = Array(log.entries.suffix(3).reversed())
            if recent.isEmpty {
                Text("還沒有事件").foregroundStyle(.secondary)
            }
            ForEach(recent) { entry in
                EventRow(entry: entry)
                    .transition(.appear)
            }
        }
        // 新事件出現
        .animation(Motion.state, value: log.entries.last?.id)
        .padding(16)
        .overviewCard()
    }
}

private struct EventRow: View {
    let entry: EventLog.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: entry.kind.symbol)
                .foregroundStyle(entry.kind.tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(entry.message)
            Spacer(minLength: 12)
            // `Text(_:format:)` 不會自己更新，視窗一直開著就會停在「3 秒前」（實測）；每分鐘重寫一次
            TimelineView(.everyMinute) { _ in
                Text(entry.date.formatted(.relative(presentation: .named)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

extension EventLog.Kind {
    var tint: Color {
        switch self {
        case .locked: Palette.leaving
        case .unlocked: Palette.near
        case .manualUnlock: Palette.accent
        case .intruded, .warning: Palette.warn
        case .unlockFailed: Palette.error
        case .info: .secondary
        }
    }

    var isUnlock: Bool {
        switch self {
        case .unlocked, .manualUnlock, .intruded: true
        case .locked, .unlockFailed, .warning, .info: false
        }
    }
}
