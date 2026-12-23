import PresenceLink
import StoreKit
import SwiftUI
import UserNotifications

@main
struct RemoteApp: App {
    @State private var model = RemoteModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 系統為了通知上的按鈕、藍牙在背景啟動 App 時不會畫畫面，所以在這裡就先建好：通知的回呼要在啟動完成前設好。
    init() {
        _ = RemoteModel.shared
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if model.pairing == nil {
                    OnboardingView(model: model).transition(.opacity)
                } else {
                    // 減少動態效果時不縮放，只淡入淡出
                    ControlView(model: model).transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            // 連結、開關、選單一律霧藍，不用系統藍
            .tint(Palette.accent)
            // 配對成功、解除配對：兩個畫面淡入淡出，不要硬切
            .animation(Motion.screen, value: model.pairing == nil)
            .task {
                // 冷啟動時 scenePhase 不一定會「變成」active，這裡也叫一次
                if scenePhase != .background { model.becameActive() }
                // 通知權限在配對成功時才要；已經配對過的（例如重新安裝、配對還在鑰匙圈裡）在這裡補問，問過的不會再跳
                if model.pairing != nil { await RemoteModel.requestNotificationPermission() }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: model.becameActive()
                case .background: model.enteredBackground()
                // 拉下控制中心、來電
                default: model.resignedActive()
                }
            }
            #if DEBUG
            // 宣傳影片的結尾蓋住整個畫面（包括導覽列的設定按鈕）
            .overlay { if model.demoEndCard { DemoEndCard() } }
            .animation(.easeInOut(duration: 0.6), value: model.demoEndCard)
            #endif
        }
    }
}

// MARK: - 設定

struct SettingsView: View {
    let model: RemoteModel
    /// 有鉸鏈的裝置（iPhone Duo）才顯示半開的選項。
    var foldable = false
    @AppStorage("keepAwakeWhenHalfOpen") private var keepAwakeWhenHalfOpen = false
    @AppStorage("trackpadHaptics") private var haptics = HapticStrength.normal
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// 通知的權限：還沒問過（`.notDetermined`）按鈕直接請系統詢問，被關掉（`.denied`）才帶去系統設定。
    /// nil 是還沒查到，或已經允許：整段不顯示。
    @State private var notificationStatus: UNAuthorizationStatus?
    @State private var confirmingUnpair = false
    @State private var showingPaywall = false
    @State private var managingSubscription = false
    @State private var restoring = false
    @State private var restoreMessage: String?
    private var store: ProStore { .shared }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    proSection
                    Section("配對的 Mac") {
                        LabeledContent("名稱", value: model.pairing?.macName ?? "—")
                        LabeledContent("連線", value: model.link.state.title)
                        Button("解除配對", role: .destructive) { confirmingUnpair = true }
                            .foregroundStyle(Palette.error)
                    }
                    // 通知已經允許就整段不顯示：沒有要使用者做的事
                    if let notificationStatus {
                        Section {
                            if notificationStatus == .notDetermined {
                                // 還沒問過時，系統設定裡還沒有這個 App 的通知選項，帶過去也找不到，直接請系統問
                                Button("允許通知") {
                                    Task {
                                        await RemoteModel.requestNotificationPermission()
                                        await checkNotifications()
                                    }
                                }
                            } else {
                                Button("打開通知設定") {
                                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                }
                            }
                        } header: {
                            Text("通知")
                        } footer: {
                            WordText(String(localized: "自動鎖定、有人手動解鎖、簡報快結束時通知你"))
                        }
                    }
                    Section {
                        Picker("震動", selection: $haptics) {
                            Text("弱").tag(HapticStrength.weak)
                            Text("一般").tag(HapticStrength.normal)
                            Text("強").tag(HapticStrength.strong)
                        }
                    } footer: {
                        WordText(String(localized: "簡報翻頁、雷射筆和觸控板的震動強度"))
                    }
                    if foldable {
                        Section {
                            Toggle("半開時保持螢幕開啟", isOn: $keepAwakeWhenHalfOpen)
                        } footer: {
                            WordText(String(localized: "立在桌上隨時看得到 Mac 的狀態，比較耗電"))
                        }
                    }
                    Section {
                        Link("隱私權政策", destination: LegalLinks.privacy)
                        Link("使用條款", destination: LegalLinks.terms)
                    } header: {
                        Text("關於")
                    } footer: {
                        WordText(String(localized: "藍牙直連，指令全程加密。Siri、動作按鈕、控制中心也能鎖定 Mac。"))
                    }
                }
                .listRowBackground(Palette.card)
            }
            .scrollContentBackground(.hidden)
            .background { Palette.background.ignoresSafeArea() }
            .navigationTitle("設定")
            .toolbar {
                Button("完成") { dismiss() }
            }
            .sheet(isPresented: $showingPaywall) { PaywallView() }
            .manageSubscriptionsSheet(isPresented: $managingSubscription)
            .task { await store.refresh() }
            .task { await checkNotifications() }
            // 從系統設定回來：看通知打開了沒有
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await checkNotifications() } }
            }
            .confirmationDialog("解除與這台 Mac 的配對？", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("解除配對", role: .destructive) {
                    model.unpair()
                    dismiss()
                }
            } message: {
                Text("之後要重新掃描 QR code，Apple Watch 也會一起解除配對")
            }
        }
    }

    private func checkNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: notificationStatus = nil
        case let status: notificationStatus = status
        }
    }

    @ViewBuilder
    private var proSection: some View {
        Section {
            // 還沒讀完購買紀錄就照上次的，買過的人不會先看到「升級」
            if store.loaded ? store.isPro : store.lastKnownPro == true {
                LabeledContent("方案", value: planName)
                if let renewal = store.renewalDate, !store.isLifetime {
                    LabeledContent("下次續訂", value: renewal.formatted(date: .abbreviated, time: .omitted))
                }
                // 買斷不用管理；家人共享的訂閱只能由購買的家人管理
                if store.subscription != nil, !store.isLifetime, !store.isFamilyShared {
                    Button("管理訂閱") { managingSubscription = true }
                }
            } else {
                Button {
                    showingPaywall = true
                } label: {
                    Label("升級 Presence Pro", systemImage: "play.rectangle.fill")
                }
                Button(restoring ? "正在恢復購買…" : "恢復購買") {
                    Task {
                        restoring = true
                        defer { restoring = false }
                        do {
                            let restored = try await store.restore()
                            restoreMessage = restored ? String(localized: "已恢復 Presence Pro。")
                                : String(localized: "這個 Apple 帳號沒有 Presence Pro 的購買紀錄。")
                        } catch {
                            restoreMessage = String(localized: "恢復購買沒有完成（\(error.localizedDescription)）。")
                        }
                    }
                }
                .disabled(restoring)
            }
        } header: {
            Text("Presence Pro")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let restoreMessage { WordText(restoreMessage) }
                WordText(String(localized: "簡報遙控、觸控板與鍵盤需要 Presence Pro，可以和家人共享"))
            }
        }
    }

    private var planName: String {
        if store.isLifetime { return String(localized: "一次買斷") }
        let name = switch store.subscription {
        case .monthly: String(localized: "月訂閱")
        case .yearly: String(localized: "年訂閱")
        case .lifetime, nil: String(localized: "已啟用")
        }
        return store.isFamilyShared ? String(localized: "\(name)（家人共享）") : name
    }
}

#if DEBUG
// MARK: - 宣傳影片（開發版的示範腳本）

struct DemoCaption: View {
    let text: String?
    /// 放在畫面上方（簡報畫面的下半部都是按鈕）。
    var top = false

    var body: some View {
        ZStack {
            if let text {
                Text(text)
                    .font(.system(size: 30, weight: .bold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                    // 舊的先淡出、新的再淡入，兩句不會疊在一起
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 16)).animation(.easeOut(duration: 0.35).delay(0.25)),
                        removal: .opacity.animation(.easeIn(duration: 0.2))))
                    .id(text)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(top ? .top : .bottom, top ? 120 : 60)
        .animation(.default, value: text)
    }
}

/// 結尾：跟 App 圖示同一組漸層與符號。
struct DemoEndCard: View {
    var body: some View {
        VStack(spacing: 22) {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.78, blue: 0.70), Color(red: 0.10, green: 0.42, blue: 0.85)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 150, height: 150)
                .overlay {
                    // 跟 App 圖示一樣：[手機] ))) [筆電]（scripts/make-icon.swift 的位置縮成 150 點）
                    ZStack {
                        Image(systemName: "iphone.gen3").font(.system(size: 44, weight: .bold)).offset(x: -40)
                        Image(systemName: "wave.3.right").font(.system(size: 22, weight: .bold)).offset(x: -15, y: 2)
                        Image(systemName: "laptopcomputer").font(.system(size: 44, weight: .bold)).offset(x: 24)
                    }
                    .foregroundStyle(.white)
                }
            Text("Presence Remote").font(.system(size: 38, weight: .bold))
            Text("搭配 Mac 上的免費 Presence")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .transition(.opacity)
    }
}
#endif
