import PresenceLink
import SwiftUI

struct LockUnlockView: View {
    @Bindable var model: AppModel
    @State private var showingPassword = false
    @State private var showingCalibration = false
    @State private var confirmingRemovePassword = false

    var body: some View {
        Form {
            Section {
                Toggle("離開時自動鎖定", isOn: $model.preferences.lockEnabled)
                Picker("訊號低於門檻多久才鎖定", selection: $model.preferences.lockDelay) {
                    ForEach([2, 5, 10, 15, 30, 60] as [TimeInterval], id: \.self) { Text(Self.seconds($0)).tag($0) }
                }
                .disabled(!model.preferences.lockEnabled)
                Picker("完全收不到訊號多久就鎖定", selection: $model.preferences.signalTimeout) {
                    ForEach([30, 60, 120, 300, 600] as [TimeInterval], id: \.self) { Text(Self.seconds($0)).tag($0) }
                }
                .disabled(!model.preferences.lockEnabled)
                Picker("鎖定方式", selection: $model.preferences.lockMethod) {
                    ForEach(LockMethod.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!model.preferences.lockEnabled)
                Toggle("鎖定後在鎖定畫面顯示原因", isOn: notifyBinding)
                    .disabled(!model.preferences.lockEnabled)
                Toggle("正在操作鍵盤或滑鼠時不鎖定", isOn: $model.preferences.stayUnlockedWhileActive)
                    .disabled(!model.preferences.lockEnabled)
                Toggle("鎖定前先通知，10 秒內動一下可以取消", isOn: warnBinding)
                    .disabled(!model.preferences.lockEnabled)
            } header: {
                Text("自動鎖定")
            } footer: {
                Notes(
                    ("antenna.radiowaves.left.and.right.slash", "收不到訊號也會在逾時後鎖定"),
                    ("hand.raised", "正在操作時最多暫緩 2 分鐘"),
                    ("display", "用螢幕保護程式時，系統的「要求密碼」要設為「立即」，否則改用直接鎖定")
                )
            }

            Section {
                Toggle("回來時自動解鎖", isOn: $model.preferences.unlockEnabled)
                Picker("解鎖方式", selection: $model.preferences.unlockMode) {
                    ForEach(UnlockMode.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!model.preferences.unlockEnabled)
                // 「只喚醒螢幕」一定會喚醒（不喚醒的話回來時什麼都不會發生），所以只有輸入密碼時才能選
                if model.preferences.unlockMode == .typePassword {
                    Toggle("靠近時喚醒螢幕", isOn: $model.preferences.wakeOnProximity)
                        .disabled(!model.preferences.unlockEnabled)
                    LabeledContent("登入密碼") {
                        HStack {
                            Text(model.hasPassword ? String(localized: "已設定") : String(localized: "未設定"))
                                .foregroundStyle(model.hasPassword ? Color.secondary : Color.red)
                            Button(model.hasPassword ? String(localized: "更改…") : String(localized: "設定…")) { showingPassword = true }
                            if model.hasPassword {
                                Button("移除") { confirmingRemovePassword = true }
                            }
                        }
                    }
                }
                if model.preferences.unlockMode == .typePassword {
                    Toggle(isOn: $model.preferences.requireCompanionConfirmation) {
                        Text("需要 iPhone 加密確認")
                        if model.link.devices.isEmpty {
                            Text("在「iPhone 遙控」配對 iPhone 後才能使用")
                        }
                    }
                    .disabled(!model.preferences.unlockEnabled || model.link.devices.isEmpty)
                }
                if model.preferences.unlockMode == .typePassword, !model.accessibilityGranted {
                    LabeledContent("輔助使用權限") {
                        HStack {
                            Text("未允許").foregroundStyle(.red)
                            Button("允許…") { Accessibility.allow() }
                        }
                    }
                }
                if model.automation.isBlockedByFailures {
                    LabeledContent {
                        HStack {
                            Button("重新輸入密碼…") { showingPassword = true }
                            Button("恢復自動解鎖") { model.resumeAutoUnlock() }
                        }
                    } label: {
                        Label("自動解鎖已停止。改過登入密碼的話，請重新輸入密碼", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            } header: {
                Text("自動解鎖")
            } footer: {
                if model.preferences.unlockMode == .handOff {
                    Notes(
                        ("applewatch", "回來時只喚醒螢幕，由 Apple Watch 或 Touch ID 解鎖"),
                        ("key", "不存密碼、不需要輔助使用權限，最安全"),
                        ("gearshape", "先到「系統設定 › 觸控 ID 與密碼」開啟用 Apple Watch 解鎖")
                    )
                } else {
                    Notes(
                        ("waveform", "訊號持續夠強才解鎖，單一筆不算"),
                        ("display", "關掉「靠近時喚醒螢幕」更安全：要按鍵盤或滑鼠才解鎖"),
                        ("lock.shield", "加密確認：iPhone 用金鑰回應才解鎖，偽造訊號解不開"),
                        ("iphone.slash", "iPhone 沒連上就不自動解鎖，改用 Apple Watch、Touch ID 或密碼")
                    )
                }
            }

            Section {
                LabeledContent("不確定門檻要設多少？") {
                    Button("開始校準…") { showingCalibration = true }
                        .disabled(!model.hasDevices)
                }
            } header: {
                Text("門檻")
            } footer: {
                Notes(
                    ("figure.walk", "到兩個位置各量 8 秒，算出每台裝置的門檻"),
                    ("dial.low", "數值越接近 0，要靠得越近")
                )
            }

            ForEach(model.preferences.devices) { device in
                Section(device.displayName) {
                    ThresholdRow(title: "解鎖門檻", value: unlockBinding(device.id), range: -99 ... -30,
                                 current: model.smoothedRSSI(for: device.id), tint: .green)
                        .disabled(!model.preferences.unlockEnabled)
                    ThresholdRow(title: "鎖定門檻", value: lockBinding(device.id), range: -100 ... -31,
                                 current: nil, tint: .orange)
                        .disabled(!model.preferences.lockEnabled)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("鎖定與解鎖")
        // 換解鎖方式帶出或收起密碼那幾列
        .animation(Motion.state, value: model.preferences.unlockMode)
        .onChange(of: model.preferences.unlockEnabled && model.preferences.unlockMode == .typePassword) { _, typesPassword in
            // 輸入密碼解鎖需要輔助使用：打開時就直接請系統詢問
            if typesPassword { Accessibility.requestIfNeeded() }
        }
        .confirmationDialog("移除密碼？", isPresented: $confirmingRemovePassword) {
            Button("移除", role: .destructive) { model.removePassword() }
            Button("保留", role: .cancel) {}
        } message: {
            Text("移除後回來時不會自動解鎖")
        }
        .sheet(isPresented: $showingPassword) { PasswordSheet(model: model) }
        .sheet(isPresented: $showingCalibration) { CalibrationSheet(model: model) }
    }

    private func lockBinding(_ id: UUID) -> Binding<Int> {
        Binding(get: { model.preferences.device(id)?.lockRSSI ?? -75 },
                set: { model.preferences.setLockRSSI($0, for: id) })
    }

    private func unlockBinding(_ id: UUID) -> Binding<Int> {
        Binding(get: { model.preferences.device(id)?.unlockRSSI ?? -60 },
                set: { model.preferences.setUnlockRSSI($0, for: id) })
    }

    private var warnBinding: Binding<Bool> {
        Binding(get: { model.preferences.warnBeforeLock }, set: { enabled in
            model.preferences.warnBeforeLock = enabled
            if enabled { Task { _ = await Notifier.requestAuthorization() } }
        })
    }

    private var notifyBinding: Binding<Bool> {
        Binding(get: { model.preferences.notifyOnLock }, set: { enabled in
            model.preferences.notifyOnLock = enabled
            if enabled { Task { _ = await Notifier.requestAuthorization() } }
        })
    }

    static func seconds(_ value: TimeInterval) -> String {
        AppModel.describe(value)
    }
}

private struct ThresholdRow: View {
    let title: LocalizedStringKey
    @Binding var value: Int
    let range: ClosedRange<Int>
    let current: Int?
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value) dBm").monospacedDigit().foregroundStyle(tint)
            }
            Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }),
                   in: Double(range.lowerBound)...Double(range.upperBound)) {
                Text(title)
            } minimumValueLabel: {
                Text("遠").font(.caption)
            } maximumValueLabel: {
                Text("近").font(.caption)
            }
            .labelsHidden()
            .tint(tint)
            if let current {
                Text("目前訊號 \(current) dBm").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct PasswordSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("設定登入密碼").font(.title3.weight(.semibold))
            Text("Presence 會先確認這是「\(NSFullUserName())」的登入密碼，再存進鑰匙圈。只有自動解鎖時才會讀出來，不會寫進任何紀錄。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("登入密碼", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("儲存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func save() {
        guard !password.isEmpty else { return }
        if let message = model.setPassword(password) {
            error = message
        } else {
            password = ""
            dismiss()
        }
    }
}
