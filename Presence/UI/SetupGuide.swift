import PresenceCore
import PresenceLink
import SwiftUI

/// 第一次設定：三步都在這一張卡片裡做完，不用跳到別頁。做完的留在原位打勾。
struct SetupGuide: View {
    let model: AppModel
    @Binding var selection: MainView.Section?

    /// 早就設定好、只是後來少了權限或密碼（例如換過 Mac、重設過權限）：總覽照常顯示，另外提醒一列就好。
    static func isRepair(_ model: AppModel) -> Bool {
        model.isDone(.device) && model.isDone(.autoStart)
    }

    var body: some View {
        let steps = AppModel.SetupStep.allCases
        let current = steps.first { !model.isDone($0) }
        VStack(alignment: .leading, spacing: 0) {
            Text(steps.count { !model.isDone($0) } == 1 ? String(localized: "再一步就好") : String(localized: "三步就好"))
                .font(.title.weight(.semibold))
                .contentTransition(.opacity)
            Text("之後人離開就上鎖，回來自動解鎖")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            ForEach(steps) { step in
                SetupStepRow(number: step.rawValue + 1, title: title(step), isDone: model.isDone(step), isCurrent: step == current) {
                    if model.isDone(step) { summary(step) }
                } content: {
                    if step == current { content(step).transition(.appear) }
                }
                .padding(.top, 22)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overviewCard()
        .animation(Motion.state, value: current)
        // 看過這張卡片的人，做完才會看到「走開試試看」
        .onAppear { model.showedSetupSteps = true }
    }

    private func title(_ step: AppModel.SetupStep) -> String {
        switch step {
        case .device: String(localized: "選你的手機或手錶")
        case .unlock: String(localized: "讓 Presence 幫你解鎖")
        case .autoStart: String(localized: "開機後自動開始")
        }
    }

    @ViewBuilder
    private func summary(_ step: AppModel.SetupStep) -> some View {
        if step == .device {
            Text(AppModel.list(model.preferences.devices.map(\.displayName)))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            // 手機加手錶一起用的人不少，這裡就能接著加
            Button("再加一台…") { selection = .devices }
                .buttonStyle(.textLink)
        }
    }

    @ViewBuilder
    private func content(_ step: AppModel.SetupStep) -> some View {
        switch step {
        case .device: DeviceStep(model: model, selection: $selection)
        case .unlock: UnlockStep(model: model)
        case .autoStart: AutoStartStep(model: model)
        }
    }
}

/// 一步：左邊數字或勾，右邊標題，現在這一步才展開內容。
private struct SetupStepRow<Summary: View, Content: View>: View {
    let number: Int
    let title: String
    let isDone: Bool
    let isCurrent: Bool
    @ViewBuilder let summary: Summary
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            badge
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(isDone || isCurrent ? .primary : .secondary)
                    Spacer(minLength: 8)
                    summary
                }
                .frame(minHeight: 32)
                content
            }
        }
    }

    private var badge: some View {
        ZStack {
            Circle().fill(isDone ? AnyShapeStyle(Palette.near) : AnyShapeStyle(Palette.accent.opacity(isCurrent ? 0.2 : 0.08)))
            if isDone {
                // 圓底在深色是淺綠，勾要用底色才看得清楚
                Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundStyle(.background)
            } else {
                Text(verbatim: "\(number)").font(.headline).foregroundStyle(isCurrent ? Palette.accent : .secondary)
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isDone ? Text("完成") : Text("第 \(number) 步"))
    }
}

// MARK: - 第一步

/// 直接列出附近最像手機或手錶的三台。貼近 Mac 的那台外框會亮起來，但不自動選，也不重新排列，免得按到別台。
private struct DeviceStep: View {
    let model: AppModel
    @Binding var selection: MainView.Section?
    @State private var shown: [UUID] = []

    private static let limit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.bluetooth.availability {
            case .unauthorized:
                Text("要先讓 Presence 使用藍牙，才找得到手機").foregroundStyle(.secondary)
                Button("允許…") { BluetoothSettings.open() }.controlSize(.large)
            case .poweredOff:
                Text("藍牙沒有打開").foregroundStyle(.secondary)
                Button("打開藍牙") { BluetoothSettings.openSwitch() }.controlSize(.large)
            case .unsupported:
                Text("藍牙\(model.bluetooth.availability.description)").foregroundStyle(.secondary)
            default:
                Label("把手機貼近 Mac，訊號最強的就是它", systemImage: "iphone.radiowaves.left.and.right")
                    .foregroundStyle(.secondary)
                ForEach(devices) { device in
                    CandidateRow(device: device, isClosest: device.id == model.closestDeviceID) { model.addDevice(device) }
                        .transition(.appear)
                }
                if devices.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在找附近的裝置…").foregroundStyle(.secondary)
                    }
                    .frame(height: 44)
                }
                HStack(spacing: 16) {
                    Button("找不到？看全部") { selection = .devices }
                    if LegacyBLEUnlock.hasSettings {
                        Button("沿用 BLEUnlock 的設定") { model.importLegacySettings() }
                    }
                }
                .buttonStyle(.textLink)
            }
        }
        .onChange(of: model.bluetooth.nearby.map(\.id), initial: true) { refill() }
        .onChange(of: model.closestDeviceID) { refill() }
        .animation(Motion.state, value: shown)
        .animation(Motion.state, value: model.closestDeviceID)
    }

    private var devices: [BluetoothMonitor.NearbyDevice] {
        shown.compactMap { id in model.bluetooth.nearby.first { $0.id == id } }
    }

    /// 已經列出來的留在原位；只有新來的更像手機或手錶、或貼得最近的那台不在裡面時，才換掉最不像的。
    private func refill() {
        // 沒有名稱的只有貼得最近時才列；列出來之後就留著，訊號一抖就不見的話按不到
        let nearby = model.bluetooth.nearby.filter { $0.name != nil || $0.id == model.closestDeviceID || shown.contains($0.id) }
        let ranked = nearby.sorted { a, b in
            let x = (Self.unlikeliness(a.name), shown.contains(a.id) ? 0 : 1, -a.rssi)
            let y = (Self.unlikeliness(b.name), shown.contains(b.id) ? 0 : 1, -b.rssi)
            return x < y
        }
        var picked = ranked.prefix(Self.limit).map(\.id)
        if let closest = model.closestDeviceID, !picked.contains(closest), nearby.contains(where: { $0.id == closest }) {
            picked = Array(picked.prefix(Self.limit - 1)) + [closest]
        }
        let kept = shown.filter(picked.contains)
        let new = kept + picked.filter { !kept.contains($0) }
        if new != shown { shown = new }
    }

    /// 鍵盤、滑鼠、耳機常常就在 Mac 旁邊，訊號最強，但選了它們人離開也不會鎖，所以排在最後。
    private static func unlikeliness(_ name: String?) -> Int {
        guard let name = name?.lowercased() else { return 1 }
        func has(_ words: [String]) -> Bool { words.contains { name.contains($0) } }
        if has(["iphone", "watch", "手機", "手錶", "phone", "pixel", "galaxy"]) { return 0 }
        if has(["keyboard", "mouse", "trackpad", "鍵盤", "滑鼠", "airpods", "buds", "耳機", "headphone", "macbook", "imac", "mac mini",
                "tv", "homepod", "speaker", "pencil"]) { return 2 }
        return 1
    }
}

private struct CandidateRow: View {
    let device: BluetoothMonitor.NearbyDevice
    let isClosest: Bool
    let choose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: DeviceIcon.symbol(for: device.name))
                .font(.title3)
                .foregroundStyle(isClosest ? Palette.near : .secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(device.name ?? MonitoredDevice.unnamed)
                .font(.body.weight(.medium))
                .lineLimit(1)
            if isClosest {
                Text("最靠近").foregroundStyle(Palette.near)
            }
            Spacer(minLength: 8)
            SignalBars(rssi: device.rssi)
            Button("這是我的", action: choose)
                .controlSize(.large)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(.background, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isClosest ? AnyShapeStyle(Palette.near) : AnyShapeStyle(.separator), lineWidth: isClosest ? 2 : 1)
        }
        // 三列的按鈕都叫「這是我的」，要聽得出是哪一台
        .accessibilityElement(children: .contain)
        .accessibilityLabel(device.name ?? MonitoredDevice.unnamed)
    }
}

// MARK: - 第二步

private struct UnlockStep: View {
    let model: AppModel
    /// 按過「允許…」：系統設定打開後，要自己把 Presence 打開，提醒一聲。
    @State private var askedForAccessibility = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            requirement("允許輔助使用", detail: askedForAccessibility ? String(localized: "在系統設定的清單裡，把 Presence 打開") : nil,
                        isDone: model.accessibilityGranted) {
                Button("允許…") {
                    askedForAccessibility = true
                    Accessibility.allow()
                }
            }
            requirement("設定登入密碼", detail: nil, isDone: model.hasPassword) {
                Button("設定密碼…") { model.showsPasswordEntry = true }
            }
            Button("不想存密碼？只叫醒螢幕，用 Apple Watch 或 Touch ID 解鎖") { model.preferences.unlockMode = .handOff }
                .buttonStyle(.textLink)
        }
        .animation(Motion.state, value: model.accessibilityGranted)
        .animation(Motion.state, value: model.hasPassword)
        .animation(Motion.state, value: askedForAccessibility)
    }

    private func requirement(_ title: LocalizedStringKey, detail: String?, isDone: Bool,
                             @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isDone ? AnyShapeStyle(Palette.near) : AnyShapeStyle(.tertiary))
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail, !isDone {
                    Text(detail).font(.callout).foregroundStyle(.secondary).transition(.appear)
                }
            }
            Spacer(minLength: 8)
            if isDone {
                Text("完成").foregroundStyle(.secondary)
            } else {
                action().controlSize(.large)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        .background(.background, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 1) }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - 第三步

private struct AutoStartStep: View {
    let model: AppModel
    @State private var launchAtLogin = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.pendingSetup.contains(.location) {
                // 不在「應用程式」資料夾時，登記了開機也開不起來，要先搬過去
                Text("要先把 Presence 移到「應用程式」資料夾").foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 8) {
                    MoveToApplicationsButton(model: model)
                    Button("先不要") { model.dismissedLocationReminder = true }
                }
                .controlSize(.large)
            } else if model.loginItemNeedsApproval {
                Text("還要在系統設定打開 Presence").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("打開登入項目設定") { LoginItem.openSettings(returningTo: .overview) }
                    Button("先不要") { model.declineLoginItem() }
                }
                .controlSize(.large)
            } else {
                HStack(spacing: 16) {
                    Toggle("重開機後 Presence 會自己打開", isOn: $launchAtLogin)
                        .toggleStyle(.switch)
                    Spacer(minLength: 8)
                    Button("完成") { error = model.finishSetup(launchAtLogin: launchAtLogin) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                if let error {
                    Text(error).font(.callout).foregroundStyle(Palette.error)
                }
            }
        }
    }
}

extension LoginItem {
    /// 在系統設定打開之後，launchd 會開新的一份接手、這一份結束：請它回到這一頁，不然視窗會直接不見。
    static func openSettings(returningTo page: MainView.Section) {
        AppInstance.requestWindowAfterHandoff(page: page)
        openSettings()
    }
}

// MARK: - 完成

/// 三步都做完：直接請他試一次，比任何說明都清楚。
struct SetupFinishedCard: View {
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(Palette.near)
                .accessibilityHidden(true)
            Text("好了，走開試試看")
                .font(.title.weight(.semibold))
            Text("帶著手機走遠一點，Mac 就會上鎖")
                .font(.title3)
                .foregroundStyle(.secondary)
            Button("看現在的狀態", action: dismiss)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 8)
        }
        .padding(.vertical, 48)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .overviewCard()
    }
}
