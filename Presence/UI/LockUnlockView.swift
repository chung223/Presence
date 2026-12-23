import PresenceCore
import PresenceLink
import SwiftUI

/// 平常只看得到五件事：離開鎖不鎖、多久後鎖、回來解不解、怎麼解、解之前問不問 iPhone。
/// 其他很少動的收在「進階」。
struct LockUnlockView: View {
    @Bindable var model: AppModel
    @State private var showingCalibration = false
    @State private var confirmingRemovePassword = false
    @AppStorage("lockUnlock.showsAdvanced") private var showsAdvanced = false

    var body: some View {
        Form {
            Section("離開時") {
                Toggle("離開時自動鎖定", isOn: $model.preferences.lockEnabled)
                Picker("離開多久後鎖定", selection: $model.preferences.lockDelay) {
                    ForEach(Self.choices([2, 5, 10, 15, 30, 60], including: model.preferences.lockDelay), id: \.self) {
                        Text(AppModel.describe($0)).tag($0)
                    }
                }
                .disabled(!model.preferences.lockEnabled)
                LabeledContent {
                    Button("幫我量…") { showingCalibration = true }
                        .disabled(!model.hasDevices)
                } label: {
                    Text("離多遠算離開")
                    Text("帶著手機走一趟就好")
                }
            }

            Section("回來時") {
                Toggle("回來時自動解鎖", isOn: $model.preferences.unlockEnabled)
                Picker(selection: $model.preferences.unlockMode) {
                    ForEach(UnlockMode.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("解鎖方式")
                    if !typesPassword {
                        Text("先到「系統設定 › 觸控 ID 與密碼」開啟用 Apple Watch 解鎖")
                    }
                }
                .disabled(!model.preferences.unlockEnabled)
                if typesPassword {
                    passwordRows
                } else if model.automation.isBlockedByFailures {
                    // 只喚醒螢幕時也一樣停著，不恢復的話回來連螢幕都不會亮
                    stoppedRow
                }
            }

            Section {
                DisclosureHeader(isExpanded: $showsAdvanced) {
                    Text("進階")
                    if adjustedCount > 0 {
                        Text("已調整 \(adjustedCount) 項").foregroundStyle(.secondary)
                    }
                }
            }
            if showsAdvanced { advanced }
        }
        .formStyle(.grouped)
        .navigationTitle("鎖定與解鎖")
        // 換解鎖方式帶出或收起密碼那幾列
        .animation(Motion.state, value: model.preferences.unlockMode)
        .task { await model.refreshNotificationStatus() }
        .onChange(of: model.preferences.unlockEnabled && typesPassword) { _, needsAccessibility in
            // 輸入密碼解鎖需要輔助使用：打開時就直接請系統詢問
            if needsAccessibility { Accessibility.requestIfNeeded() }
        }
        .confirmationDialog("移除密碼？", isPresented: $confirmingRemovePassword) {
            Button("移除", role: .destructive) { model.removePassword() }
            Button("保留", role: .cancel) {}
        } message: {
            Text("移除後回來時不會自動解鎖")
        }
        .sheet(isPresented: $showingCalibration) { CalibrationSheet(model: model) }
    }

    private var typesPassword: Bool { model.preferences.unlockMode == .typePassword }

    // MARK: 登入密碼與 iPhone

    @ViewBuilder
    private var passwordRows: some View {
        LabeledContent("登入密碼") {
            HStack {
                Text(model.hasPassword ? String(localized: "已設定") : String(localized: "未設定"))
                    .foregroundStyle(model.hasPassword ? Color.secondary : Palette.error)
                Button(model.hasPassword ? String(localized: "更改…") : String(localized: "設定…")) { model.showsPasswordEntry = true }
                if model.hasPassword {
                    Button("移除") { confirmingRemovePassword = true }
                }
            }
        }
        if !model.accessibilityGranted {
            LabeledContent {
                HStack {
                    Text("未允許").foregroundStyle(Palette.error)
                    Button("允許…") { Accessibility.allow() }
                }
            } label: {
                Text("輔助使用權限")
                Text("要允許才能幫你輸入密碼")
            }
        }
        if model.automation.isBlockedByFailures { stoppedRow }
        Toggle(isOn: $model.preferences.requireCompanionConfirmation) {
            Text("解鎖前先問 iPhone")
            Text(model.link.devices.isEmpty ? String(localized: "在「iPhone 遙控」配對 iPhone 後才能使用")
                 : String(localized: "只有你配對的 iPhone 答得出來"))
        }
        .disabled(!model.preferences.unlockEnabled || model.link.devices.isEmpty)
    }

    private var stoppedRow: some View {
        LabeledContent {
            HStack {
                if typesPassword {
                    Button("重新輸入密碼…") { model.showsPasswordEntry = true }
                }
                Button("恢復自動解鎖") { model.resumeAutoUnlock() }
            }
        } label: {
            Text("自動解鎖已停止").foregroundStyle(Palette.error)
            if typesPassword {
                Text("改過登入密碼的話，請重新輸入")
            }
        }
    }

    // MARK: 進階

    @ViewBuilder
    private var advanced: some View {
        Section("鎖定") {
            Group {
                Picker("完全收不到訊號多久就鎖定", selection: $model.preferences.signalTimeout) {
                    ForEach(Self.choices(LockCorrection.signalTimeoutSteps, including: model.preferences.signalTimeout), id: \.self) {
                        Text(AppModel.describe($0)).tag($0)
                    }
                }
                Picker(selection: $model.preferences.lockMethod) {
                    ForEach(LockMethod.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("鎖定方式")
                    if model.preferences.lockMethod == .screensaver {
                        Text("系統設定的「要求密碼」要選「立即」")
                    }
                }
                Toggle(isOn: $model.preferences.stayUnlockedWhileActive) {
                    Text("正在操作鍵盤或滑鼠時不鎖定")
                    Text("最多等 2 分鐘")
                }
                Toggle(isOn: notifying(\.warnBeforeLock)) {
                    Text("鎖定前先通知")
                    Text("10 秒內動一下就取消")
                }
                Toggle("鎖定後在鎖定畫面顯示原因", isOn: notifying(\.notifyOnLock))
                if model.notificationsDenied, model.preferences.warnBeforeLock || model.preferences.notifyOnLock {
                    NotificationsOffRow()
                }
            }
            .disabled(!model.preferences.lockEnabled)
        }
        // 「只喚醒螢幕」一定會喚醒（不喚醒的話回來時什麼都不會發生），所以只有輸入密碼時才能選
        if typesPassword {
            Section("解鎖") {
                Toggle(isOn: $model.preferences.wakeOnProximity) {
                    Text("靠近時喚醒螢幕")
                    Text("關掉更安全：要按鍵盤或滑鼠才解鎖")
                }
                .disabled(!model.preferences.unlockEnabled)
            }
        }
        ForEach(model.preferences.devices) { device in
            Section(device.displayName) {
                DistanceSlider(model: model, device: device, title: "靠多近才解鎖", rssi: unlockBinding(device.id), tint: Palette.near)
                    .disabled(!model.preferences.unlockEnabled)
                DistanceSlider(model: model, device: device, title: "離多遠就鎖定", rssi: lockBinding(device.id),
                               tint: Color(nsColor: .tertiaryLabelColor))
                    .disabled(!model.preferences.lockEnabled)
            }
        }
    }

    /// 進階裡跟預設不一樣的有幾項。收起來時也看得出自己動過。
    private var adjustedCount: Int {
        let p = model.preferences, standard = Preferences()
        return [
            p.signalTimeout != standard.signalTimeout,
            p.lockMethod != standard.lockMethod,
            p.stayUnlockedWhileActive != standard.stayUnlockedWhileActive,
            p.warnBeforeLock != standard.warnBeforeLock,
            p.notifyOnLock != standard.notifyOnLock,
            typesPassword && p.wakeOnProximity != standard.wakeOnProximity,
        ].count { $0 } + p.devices.count {
            let untouched = MonitoredDevice(id: $0.id)
            return $0.unlockRSSI != untouched.unlockRSSI || $0.lockRSSI != untouched.lockRSSI
        }
    }

    /// 從舊版匯入的、或示範用的值可能不在清單裡；一併列出來，不然那一格會是空的。
    static func choices(_ list: [TimeInterval], including current: TimeInterval) -> [TimeInterval] {
        Set(list).union([current]).sorted()
    }

    private func lockBinding(_ id: UUID) -> Binding<Int> {
        Binding(get: { model.preferences.device(id)?.lockRSSI ?? -75 },
                set: { model.preferences.setLockRSSI(min($0, DistanceSlider.range.upperBound - 1), for: id) })
    }

    private func unlockBinding(_ id: UUID) -> Binding<Int> {
        Binding(get: { model.preferences.device(id)?.unlockRSSI ?? -60 },
                set: { model.preferences.setUnlockRSSI(max($0, DistanceSlider.range.lowerBound + 1), for: id) })
    }

    /// 要發通知的開關：打開時順便請系統詢問，不然打開了也不會響。
    private func notifying(_ path: WritableKeyPath<Preferences, Bool>) -> Binding<Bool> {
        Binding(get: { model.preferences[keyPath: path] }, set: { enabled in
            model.preferences[keyPath: path] = enabled
            if enabled { Task { await model.requestNotifications() } }
        })
    }
}

/// 左近右遠，跟總覽的距離尺同一個方向；下面的小圖示是那台裝置現在的位置。數字只在滑鼠停著時出現。
private struct DistanceSlider: View {
    let model: AppModel
    let device: MonitoredDevice
    let title: LocalizedStringKey
    @Binding var rssi: Int
    let tint: Color

    /// 兩支滑桿用同一個範圍，上下的位置才對得起來。解鎖一定要比鎖定近，所以各讓一格（見 `lockBinding`）。
    static let range = -100 ... -30
    /// 滑桿的圓點不會超出兩端，中心離邊緣大約這麼多。
    private static let knobInset: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            HStack(alignment: .top, spacing: 10) {
                Text("近").foregroundStyle(.secondary)
                VStack(spacing: 2) {
                    Slider(value: Binding(get: { Double(-rssi) }, set: { rssi = -Int($0.rounded()) }),
                           in: Double(-Self.range.upperBound)...Double(-Self.range.lowerBound)) { Text(title) }
                        .labelsHidden()
                        .tint(tint)
                        .help("\(rssi) dBm")
                        // 滑桿裡存的是反過來的數字，旁白要念真正的
                        .accessibilityValue("\(rssi) dBm")
                    PerSecond(model: model, read: { $0.smoothedRSSI(for: device.id) }) { spot($0) }
                        .frame(height: 16)
                }
                Text("遠").foregroundStyle(.secondary)
            }
        }
    }

    private func spot(_ current: Int?) -> some View {
        GeometryReader { proxy in
            if let current {
                let clamped = min(max(current, Self.range.lowerBound), Self.range.upperBound)
                let share = Double(Self.range.upperBound - clamped) / Double(Self.range.count - 1)
                Image(systemName: DeviceIcon.symbol(for: device.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .position(x: Self.knobInset + share * (proxy.size.width - 2 * Self.knobInset), y: proxy.size.height / 2)
                    .animation(Motion.state, value: current)
                    .help("目前訊號 \(current) dBm")
                    .accessibilityHidden(true)
            }
        }
    }
}

struct PasswordSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?
    @State private var checking: Task<Void, Never>?
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("設定登入密碼").font(.title3.weight(.semibold))
            Text("「\(NSFullUserName())」登入這台 Mac 的密碼").foregroundStyle(.secondary)
            SecureField("登入密碼", text: $password)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($isTyping)
                .onSubmit(save)
                .disabled(model.isCheckingPassword)
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(Palette.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.appear)
            }
            Notes(
                ("checkmark.shield", "確認密碼正確，才存進鑰匙圈"),
                ("lock", "只在自動解鎖時讀出來，不寫進任何紀錄")
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if model.isCheckingPassword {
                    ProgressView().controlSize(.small)
                    Text("正在確認…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("儲存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || model.isCheckingPassword)
            }
        }
        .padding(20)
        .frame(width: 420)
        .animation(Motion.state, value: error)
        .onDisappear { checking?.cancel() }
    }

    private func save() {
        // 還沒開始確認前又按一次的話，後一個會蓋掉前一個，關掉視窗時就取消不到真正在跑的那個
        guard !password.isEmpty, checking == nil, !model.isCheckingPassword else { return }
        error = nil
        checking = Task {
            defer { checking = nil }
            switch await model.setPassword(password) {
            case .saved:
                password = ""
                dismiss()
            case .rejected(let message):
                error = message
                isTyping = true
            case .cancelled: break
            }
        }
    }
}
