import Carbon.HIToolbox
import PresenceLink
import SwiftUI
import UserNotifications

struct GeneralView: View {
    @Bindable var model: AppModel
    @State private var loginError: String?
    @State private var notificationStatus: UNAuthorizationStatus = .notDetermined
    @State private var shortcuts: [String] = []
    @State private var cameraDenied = false
    @State private var autoUpdate = Updater.shared.automaticallyChecks
    @State private var confirmingImport = false
    @State private var importResult: Bool?
    @State private var moving = false
    @State private var moveError: String?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { model.loginItemEnabled },
                    set: { loginError = model.setLaunchAtLogin($0) }
                )) {
                    Text("登入時自動啟動")
                    Text("切換時 Presence 會重新開啟")
                }
                if model.loginItemNeedsApproval {
                    LabeledContent("需要你在系統設定允許") {
                        Button("打開登入項目設定") { LoginItem.openSettings() }
                    }
                }
                if let loginError {
                    Text(loginError).font(.callout).foregroundStyle(.red)
                }
                // 總覽按過「不要再提醒」後，這裡是唯一的入口
                if model.showsMoveToApplicationsInGeneral {
                    LabeledContent("Presence 不在「應用程式」資料夾") {
                        Button("移過去並重新開啟") {
                            moving = true
                            Task {
                                moveError = await model.moveToApplications()
                                moving = false
                            }
                        }
                        .disabled(moving)
                    }
                    if let moveError {
                        Text(moveError).font(.callout).foregroundStyle(.red)
                    }
                }
            } header: {
                Text("啟動")
            } footer: {
                Text("當機或被系統結束時自動重開，從選單結束則不會")
            }

            Section {
                LabeledContent("立即鎖定的快捷鍵") {
                    HotKeyRecorder(hotKey: $model.preferences.lockHotKey)
                }
                if model.hotKeyConflict {
                    Text("這組快捷鍵已被其他 App 使用，請換一組").font(.callout).foregroundStyle(.red)
                }
            } header: {
                Text("快捷鍵與捷徑")
            } footer: {
                Notes(
                    ("keyboard", "在任何 App 按下就立即鎖定"),
                    ("square.stack.3d.up", "「捷徑」App 也能鎖定、暫停、恢復、取得狀態")
                )
            }

            Section {
                Picker("離開時執行", selection: $model.preferences.shortcutOnLeave) {
                    Text("不執行").tag(String?.none)
                    ForEach(shortcutChoices(model.preferences.shortcutOnLeave), id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("回來時執行", selection: $model.preferences.shortcutOnReturn) {
                    Text("不執行").tag(String?.none)
                    ForEach(shortcutChoices(model.preferences.shortcutOnReturn), id: \.self) { Text($0).tag(Optional($0)) }
                }
            } header: {
                Text("自動執行捷徑")
            } footer: {
                Text("鎖定時執行「離開時」，解鎖時執行「回來時」")
            }

            Section {
                Toggle("裝置不在時有人手動解鎖，就拍一張照片", isOn: photoBinding)
                if cameraDenied {
                    Text("到「系統設定 › 隱私權與安全性 › 相機」打開 Presence")
                        .font(.callout).foregroundStyle(.red)
                }
                if model.preferences.capturePhotoOnIntrusion {
                    LabeledContent("照片位置") {
                        Button("打開資料夾") {
                            if let dir = CameraCapture.directory {
                                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(dir)
                            }
                        }
                    }
                }
            } header: {
                Text("拍照存證")
            } footer: {
                Notes(
                    ("internaldrive", "照片只存在這台 Mac，30 天後刪除，可在「紀錄」查看"),
                    ("video", "拍照時相機的綠燈會亮"),
                    ("touchid", "自己用 Touch ID 解鎖時若偵測不到裝置，也會拍到你")
                )
            }

            Section {
                Toggle("鎖定時暫停播放，解鎖後繼續", isOn: $model.preferences.pauseMedia)
            } header: {
                Text("播放")
            } footer: {
                Text("Music、Spotify、瀏覽器影片都適用")
            }

            Section {
                Toggle("主動模式", isOn: $model.preferences.activeMode)
                if model.preferences.activeMode {
                    LabeledContent("連線狀態", value: connectionText)
                }
            } header: {
                Text("藍牙")
            } footer: {
                Notes(
                    ("bolt.horizontal", "主動模式較穩定，但可能干擾藍牙鍵盤、耳機或個人熱點"),
                    ("ear", "被動模式只收廣播，不干擾其他裝置")
                )
            }

            Section {
                // 進階功能，平常收起來
                DisclosureGroup("事件腳本") {
                    LabeledContent("腳本位置") {
                        Text(EventScript.url?.path(percentEncoded: false) ?? "—")
                            .textSelection(.enabled)
                            .font(.callout.monospaced())
                    }
                    LabeledContent("狀態") {
                        HStack {
                            Text(EventScript.isInstalled ? String(localized: "已安裝") : String(localized: "未安裝")).foregroundStyle(.secondary)
                            Button("打開資料夾") {
                                if let dir = EventScript.directory { NSWorkspace.shared.open(dir) }
                            }
                        }
                    }
                    Notes(
                        ("terminal", "放一個名為 event 的可執行檔，鎖定或解鎖時執行，與 BLEUnlock 相容"),
                        ("1.circle", "參數一：away、lost、unlocked、intruded"),
                        ("2.circle", "參數二：訊號強度")
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            Section("權限") {
                LabeledContent("藍牙") {
                    if model.bluetooth.availability == .unauthorized {
                        Button("打開設定") { BluetoothSettings.open() }
                    } else {
                        Text(model.bluetooth.availability.description).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("輔助使用") {
                    if model.accessibilityGranted {
                        Text("已允許").foregroundStyle(.secondary)
                    } else {
                        Button("允許…") { Accessibility.allow() }
                    }
                }
                LabeledContent("通知") {
                    switch notificationStatus {
                    case .authorized, .provisional:
                        Text("已允許").foregroundStyle(.secondary)
                    case .denied:
                        Button("打開設定") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    default:
                        Button("允許通知") {
                            Task {
                                _ = await Notifier.requestAuthorization()
                                notificationStatus = await Notifier.authorizationStatus()
                            }
                        }
                    }
                }
            }

            if LegacyBLEUnlock.hasSettings || model.legacyAppRunning {
                Section("舊版 BLEUnlock") {
                    if LegacyBLEUnlock.hasSettings {
                        LabeledContent("裝置與門檻（不含密碼）") {
                            HStack {
                                if let importResult {
                                    Text(importResult ? String(localized: "已匯入") : String(localized: "找不到 BLEUnlock 的設定"))
                                        .foregroundStyle(importResult ? Color.secondary : Color.red)
                                }
                                Button("沿用 BLEUnlock 的設定") { confirmingImport = true }
                            }
                        }
                    }
                    if model.legacyAppRunning {
                        LabeledContent("舊版正在執行，會互相干擾") {
                            Button("結束舊版") { model.quitLegacyApp() }
                        }
                    }
                }
            }

            Section("關於") {
                LabeledContent("版本") {
                    HStack {
                        Text(Updater.versionDescription).monospacedDigit()
                        Button("檢查更新…") { Updater.shared.checkForUpdates() }
                    }
                }
                Toggle("自動檢查更新", isOn: $autoUpdate)
                    .onChange(of: autoUpdate) { Updater.shared.automaticallyChecks = autoUpdate }
                Text("Presence 的想法來自 Takeshi Sone 的 BLEUnlock（MIT 授權），為新版 macOS 重新設計與實作")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("一般")
        // 自己切開關帶出或收起的欄位
        .animation(Motion.state, value: model.preferences.activeMode)
        .animation(Motion.state, value: model.preferences.capturePhotoOnIntrusion)
        .confirmationDialog("沿用 BLEUnlock 的設定？", isPresented: $confirmingImport) {
            Button("沿用") { importResult = model.importLegacySettings() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("會覆蓋目前的門檻與開關")
        }
        .task {
            model.refreshStatus()
            notificationStatus = await Notifier.authorizationStatus()
            shortcuts = await ShortcutsRunner.list()
        }
    }

    /// 捷徑清單；已選的捷徑如果被刪掉或改名，仍保留在選項裡，免得選單變成空白。
    private func shortcutChoices(_ selected: String?) -> [String] {
        guard let selected, !shortcuts.contains(selected) else { return shortcuts }
        return [selected] + shortcuts
    }

    private var photoBinding: Binding<Bool> {
        Binding(get: { model.preferences.capturePhotoOnIntrusion }, set: { enabled in
            guard enabled else {
                model.preferences.capturePhotoOnIntrusion = false
                return
            }
            Task {
                let granted = await CameraCapture.requestAccess()
                cameraDenied = !granted
                model.preferences.capturePhotoOnIntrusion = granted
            }
        })
    }

    private var connectionText: String {
        let total = model.preferences.devices.count
        let connected = model.bluetooth.connections.values.filter { $0 == .connected }.count
        return total == 0 ? String(localized: "沒有監控中的裝置") : String(localized: "已連線 \(connected) 台，共 \(total) 台")
    }
}

/// 按一下開始錄製，接著按下想要的組合鍵；Esc 取消。
private struct HotKeyRecorder: View {
    @Binding var hotKey: HotKey?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack {
            Button(recording ? String(localized: "按下新的組合鍵…") : (hotKey?.display ?? String(localized: "設定…"))) {
                recording ? stop() : start()
            }
            .monospaced(hotKey != nil && !recording)
            if hotKey != nil, !recording {
                Button("清除") { hotKey = nil }
            }
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stop()
                return nil
            }
            guard let key = HotKey(event: event) else {
                NSSound.beep()
                return nil
            }
            hotKey = key
            stop()
            return nil
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
