import PresenceLink
import StoreKit
import SwiftUI
import UserNotifications
import VisionKit

@main
struct RemoteApp: App {
    @State private var model = RemoteModel.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
            // 配對成功、解除配對：兩個畫面淡入淡出，不要硬切
            .animation(Motion.screen, value: model.pairing == nil)
            .task {
                // 冷啟動時 scenePhase 不一定會「變成」active，這裡也叫一次
                model.link.refresh(eager: true)
                // 通知權限在配對成功時才要；已經配對過的（例如重新安裝、配對還在鑰匙圈裡）在這裡補問，問過的不會再跳
                if model.pairing != nil { await RemoteModel.requestNotificationPermission() }
            }
            // 打開 App 就是要用：還沒連上的話不要只等系統的待命連線，馬上搜尋 Mac
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.link.refresh(eager: true) }
            }
            #if DEBUG
            // 宣傳影片的結尾蓋住整個畫面（包括導覽列的設定按鈕）
            .overlay { if model.demoEndCard { DemoEndCard() } }
            .animation(.easeInOut(duration: 0.6), value: model.demoEndCard)
            #endif
        }
    }
}

// MARK: - 配對

struct OnboardingView: View {
    let model: RemoteModel
    @State private var scanning = false
    @State private var invalidCode = false

    /// 模擬器沒有相機；截圖的示範模式照樣顯示成可以按。
    private var scannerAvailable: Bool {
        #if DEBUG
        if RemoteModel.isDemo { return true }
        #endif
        return DataScannerViewController.isSupported
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 72))
                .foregroundStyle(.tint)
            Text("Presence Remote").font(.largeTitle.bold())
            Text("用 iPhone 和手錶控制你的 Mac")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Label("Mac：iPhone 遙控 › 配對新的 iPhone", systemImage: "1.circle")
                Label("掃描 Mac 上的 QR code", systemImage: "2.circle")
            }
            .font(.callout)
            Spacer()
            if invalidCode {
                Text("這不是 Presence 的配對 QR code。").foregroundStyle(.red)
                    .transition(.appear)
            }
            if scannerAvailable {
                Button {
                    scanning = true
                } label: {
                    Label("掃描 QR code", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                // 按鈕灰掉看不出原因，直接說
                Text("這台裝置不能用相機掃描 QR code")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .animation(Motion.state, value: invalidCode)
        .padding(28)
        .sheet(isPresented: $scanning) {
            QRScannerView { code in
                scanning = false
                invalidCode = !model.pair(with: code)
            }
            .ignoresSafeArea()
        }
    }
}

/// 用 VisionKit 掃 QR code，掃到第一個就回傳。
struct QRScannerView: UIViewControllerRepresentable {
    let onFound: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFound: onFound) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onFound: (String) -> Void
        private var done = false

        init(onFound: @escaping (String) -> Void) {
            self.onFound = onFound
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in items {
                if case .barcode(let code) = item, let text = code.payloadStringValue {
                    done = true
                    scanner.stopScanning()
                    onFound(text)
                    return
                }
            }
        }
    }
}

// MARK: - 控制

/// 主畫面：上面是 Mac 的狀態，下面兩張大卡片並排（立即鎖定、簡報遙控），再下面是暫停。
/// 簡報遙控是 Presence Pro 的功能：沒有 Pro 時卡片上有「PRO」標記，點了打開付費畫面。
/// 寬度夠（iPhone Duo 展開的內螢幕）時排成兩欄：左欄狀態與暫停，右欄三張卡片。
struct ControlView: View {
    let model: RemoteModel
    @State private var showingSettings = false
    @State private var presenting = false
    @State private var controlling = false
    /// 從哪個功能打開付費畫面。跟顯示狀態是同一個值：分成兩個 @State 時，sheet 裡讀到的是舊的值（2026-11-07 實測）。
    @State private var paywall: PaywallSource?
    /// 付費畫面是從哪個功能打開的：關掉時已經是 Pro，就直接打開那個功能（`paywall` 那時已經是 nil）。
    @State private var paywallSource: PaywallSource?
    @State private var successCount = 0
    /// 「立即鎖定」送出中：卡片上的鎖頭換成轉圈。
    @State private var locking = false
    /// 暫停或恢復送出中：那一列的圖示換成轉圈，再按不會重送。
    @State private var pausing = false
    /// 可用寬度夠排兩欄。
    @State private var wide = false
    /// 摺線在視窗裡的位置：兩欄的空隙要對準它。
    @State private var foldX: CGFloat?
    /// 兩欄時把畫面的高度用滿：捲動區扣掉安全區域後的高度。
    @State private var viewportHeight: CGFloat = 0
    /// 有鉸鏈的裝置（iPhone Duo）。
    @State private var foldable = false
    /// 半開：畫面被摺線分成兩半。立在桌上時，看的那一半整面是狀態，手放的那一半是按鈕。
    @State private var folded = false
    /// 半開立在桌上當狀態牌時不讓螢幕熄掉。預設關：常亮比較耗電。
    @AppStorage("keepAwakeWhenHalfOpen") private var keepAwakeWhenHalfOpen = false
    /// 卡片放大成整個畫面、關掉時縮回卡片。
    @Namespace private var zoom
    private var store: ProStore { .shared }

    var body: some View {
        NavigationStack {
            content
            // 量可用寬度（扣掉左右邊距）決定排一欄或兩欄，不看裝置型號
            .onGeometryChange(for: Bool.self) { $0.size.width - 32 >= 700 } action: { wide = $0 }
            .background { FoldReader { foldX = $0 } }
            .background {
                if #available(iOS 27.1, *) { HingeReader { foldable = $0 } }
            }
            .animation(Motion.state, value: folded)
            .onChange(of: folded) { applyKeepAwake() }
            .onChange(of: keepAwakeWhenHalfOpen, initial: true) { applyKeepAwake() }
            // 這裡量到的高度已經扣掉安全區域（標題列、底部橫條）
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded() } action: { viewportHeight = $0 }
            .navigationTitle(model.pairing?.macName ?? "Presence")
            .toolbar {
                Button("設定", systemImage: "gearshape") { showingSettings = true }
            }
            // 打開 App、下拉更新只是看狀態：不轉圈、不留錯誤，連不上看狀態卡的連線標籤
            .refreshable { await model.perform(.status, quiet: true) }
            .task { await model.perform(.status, quiet: true) }
            .sheet(isPresented: $showingSettings) { SettingsView(model: model, foldable: foldable) }
            .sheet(item: $paywall, onDismiss: paywallDismissed) { PaywallView(forRemoteInput: $0 == .remoteInput) }
            // 放大過場預設可以往下滑關掉；這兩個畫面整面都在收手勢（翻頁、移游標），要關掉
            .fullScreenCover(isPresented: $presenting, onDismiss: applyKeepAwake) {
                PresenterView(model: model)
                    .navigationTransition(.zoom(sourceID: ZoomSource.presenter, in: zoom))
                    .interactiveDismissDisabled()
            }
            .fullScreenCover(isPresented: $controlling, onDismiss: applyKeepAwake) {
                RemoteInputView(model: model)
                    .navigationTransition(.zoom(sourceID: ZoomSource.remoteInput, in: zoom))
                    .interactiveDismissDisabled()
            }
            #if DEBUG
            .onAppear {
                // 量藍牙表現時直接打開觸控板畫面，不用人點
                if UserDefaults.standard.bool(forKey: "PresenceTrackpadDrive") { controlling = true }
                if RemoteModel.isDemo {
                    switch UserDefaults.standard.string(forKey: "PresenceDemoState") {
                    case "presenter": presenting = true
                    case "trackpad": controlling = true
                    case "paywall": paywall = .presenter
                    case "settings": showingSettings = true
                    default: break
                    }
                }
            }
            #endif
            .sensoryFeedback(.success, trigger: successCount)
            #if DEBUG
            .overlay(alignment: .bottom) { DemoCaption(text: model.demoCaption) }
            .onChange(of: model.demoPresenter) { _, on in presenting = on }
            .onChange(of: model.demoTrackpad) { _, on in controlling = on }
            #endif
        }
    }

    // MARK: 版面

    /// iPhone Duo 半開時用疊放排列把畫面分在摺線兩邊；合上、全開時兩層疊在一起，就是原本的版面。
    @ViewBuilder
    private var content: some View {
        if #available(iOS 27.1, *), foldable {
            ArrangementView {
                Group {
                    if folded { handHalf } else { scroll }
                }
                .background { ArrangementReader { folded = !$0 } }
            } secondary: {
                if folded { board } else { Color.clear.allowsHitTesting(false) }
            }
            .arrangementViewStyle(.overlay)
        } else {
            scroll
        }
    }

    private var scroll: some View {
        ScrollView {
            Group {
                if wide {
                    // 展開的大螢幕：兩欄都撐滿高度。左邊是放大的狀態，右邊的卡片跟著變高，不留半個畫面的空白。
                    // 錯誤可能來自任一欄（鎖定在右、暫停在左），放在兩欄下方、橫跨整個寬度
                    VStack(spacing: 14) {
                        HStack(alignment: .top, spacing: 14) {
                            VStack(spacing: 14) {
                                StatusCard(status: model.link.status, connection: model.link.state,
                                           lastUpdate: model.link.lastUpdate, hero: true)
                                    .frame(maxHeight: .infinity)
                                pauseRow
                            }
                            // 左邊距 16、兩欄間隔 14：左欄的右緣停在摺線左邊 7 點，空隙正好跨在摺線上
                            .frame(width: foldX.map { max($0 - 16 - 7, 240) })
                            VStack(spacing: 14) {
                                actionCards(fill: true)
                                    .frame(maxHeight: .infinity)
                                remoteInputCard
                            }
                        }
                        errorText
                    }
                    .frame(minHeight: max(viewportHeight - 32, 0))
                } else {
                    VStack(spacing: 14) {
                        statusCard
                        actionCards(fill: false)
                        remoteInputCard
                        errorText
                        pauseRow
                    }
                }
            }
            .padding()
            .animation(Motion.state, value: model.lastError)
            .animation(Motion.state, value: locking)
            .animation(Motion.state, value: pausing)
            .animation(Motion.state, value: model.link.status?.pausedUntil)
        }
    }

    /// 半開時看的那一半：整面都是狀態，像桌上的一塊牌子，走過瞄一眼就知道 Mac 鎖了沒。
    private var board: some View {
        StatusCard(status: model.link.status, connection: model.link.state,
                   lastUpdate: model.link.lastUpdate, hero: true)
            .padding()
    }

    /// 半開時手放的那一半：只有按鈕，把這一半用滿。兩張大卡片吃掉剩下的高度，像筆電拿或像書本拿都是同一個排法。
    private var handHalf: some View {
        VStack(spacing: 14) {
            actionCards(fill: true)
            remoteInputCard
            pauseRow
            errorText
        }
        .padding()
        .animation(Motion.state, value: model.lastError)
    }

    // MARK: 區塊

    private var statusCard: some View {
        StatusCard(status: model.link.status, connection: model.link.state, lastUpdate: model.link.lastUpdate)
    }

    private func actionCards(fill: Bool) -> some View {
        HStack(spacing: 12) {
            Button { lock() } label: {
                ActionCard(title: "立即鎖定", detail: Text("鎖定 \(model.pairing?.macName ?? "Mac")"),
                           symbol: "lock.fill", style: .lock, bounce: successCount, busy: locking, fill: fill)
            }
            .buttonStyle(CardPressStyle())

            Button { openPresenter() } label: {
                ActionCard(title: "簡報遙控", detail: Text("翻頁、計時，\n手錶也能用"),
                           symbol: "play.rectangle.fill", style: .presenter, badge: store.isPro ? nil : "PRO", fill: fill)
            }
            .buttonStyle(CardPressStyle())
            .matchedTransitionSource(id: ZoomSource.presenter, in: zoom) { $0.clipShape(.rect(cornerRadius: 26)) }
        }
    }

    private var remoteInputCard: some View {
        Button { openRemoteInput() } label: {
            RemoteInputCard(badge: store.isPro ? nil : "PRO")
        }
        .buttonStyle(CardPressStyle())
        .matchedTransitionSource(id: ZoomSource.remoteInput, in: zoom) { $0.clipShape(.rect(cornerRadius: 26)) }
    }

    private var pauseRow: some View {
        PauseRow(status: model.link.status, busy: pausing) { run($0) }
    }

    /// 錯誤放在卡片正下方：按了卡片，眼睛就在那附近。
    @ViewBuilder
    private var errorText: some View {
        if let error = model.lastError {
            Text(error).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .transition(.appear)
        }
    }

    // MARK: 動作

    /// 簡報與觸控板畫面自己會保持常亮、關掉時恢復，所以它們開著時不碰，關掉後（`onDismiss`）再套一次。
    private func applyKeepAwake() {
        guard !presenting, !controlling else { return }
        UIApplication.shared.isIdleTimerDisabled = folded && keepAwakeWhenHalfOpen
    }

    /// 暫停、恢復：比照「立即鎖定」，送出中忽略再按。
    private func run(_ command: LinkCommand) {
        guard !pausing else { return }
        pausing = true
        Task {
            if case .success = await model.perform(command) { successCount += 1 }
            pausing = false
        }
    }

    private func lock() {
        guard !locking else { return }
        locking = true
        Task {
            if case .success = await model.perform(.lock) { successCount += 1 }
            locking = false
        }
    }

    private func openPresenter() {
        Task {
            if await store.checkPro() { presenting = true } else { showPaywall(.presenter) }
        }
    }

    private func openRemoteInput() {
        Task {
            if await store.checkPro() { controlling = true } else { showPaywall(.remoteInput) }
        }
    }

    private func showPaywall(_ source: PaywallSource) {
        paywallSource = source
        paywall = source
    }

    /// 買完（或恢復購買）關掉付費畫面：直接打開剛才點的功能，不用再點一次卡片。
    private func paywallDismissed() {
        let source = paywallSource
        paywallSource = nil
        guard store.isPro, let source else { return }
        switch source {
        case .presenter: presenting = true
        case .remoteInput: controlling = true
        }
    }
}

/// 主畫面的大卡片。鎖定是橘色實心；簡報遙控用簡報畫面的深色舞台，配橘色圖示。
private struct ActionCard: View {
    enum Style { case lock, presenter }

    let title: LocalizedStringKey
    let detail: Text
    let symbol: String
    let style: Style
    var badge: String?
    /// 數字變了，圖示彈一下（鎖定成功）。
    var bounce = 0
    /// 送出中：圖示換成轉圈。
    var busy = false
    /// 把上層給的高度用滿（展開的大螢幕）。
    var fill = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ZStack {
                    if busy {
                        ProgressView().tint(.white).transition(.opacity)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(.white)
                            .symbolEffect(.bounce, value: bounce)
                            .transition(.opacity)
                    }
                }
                .frame(width: 48, height: 48)
                .background {
                    switch style {
                    case .lock: Circle().fill(.white.opacity(0.22))
                    case .presenter: Circle().fill(LinearGradient.stageOrange)
                    }
                }
                .animation(Motion.state, value: busy)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(LinearGradient.stageOrange, in: Capsule())
                } else if style == .presenter {
                    // 鎖定是按了就做，不是進下一頁，所以不放箭頭
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 16)
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
            detail
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 168, maxHeight: fill ? .infinity : nil, alignment: .topLeading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            switch style {
            case .lock:
                shape.fill(LinearGradient(colors: [Color(red: 1.0, green: 0.62, blue: 0.2), Color(red: 0.93, green: 0.36, blue: 0.06)],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
            case .presenter:
                ZStack {
                    shape.fill(Color(red: 0.07, green: 0.075, blue: 0.09))
                    shape.fill(RadialGradient(colors: [Color.orange.opacity(0.28), .clear], center: .bottomTrailing,
                                              startRadius: 0, endRadius: 190))
                    shape.strokeBorder(.white.opacity(0.08), lineWidth: 1)
                }
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// 摺線在視窗裡的 x 位置（點）。摺線在整個螢幕的正中央，但 iPhone Duo 展開時 App 的視窗不含右側的系統欄，
/// 視窗的中線不是摺線，所以要拿視窗所在的螢幕來算。沒有視窗時回報 nil。
struct FoldReader: UIViewRepresentable {
    let onChange: (CGFloat?) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
    }

    final class Probe: UIView {
        var onChange: ((CGFloat?) -> Void)?
        private var last: CGFloat?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        private func report() {
            var fold: CGFloat?
            if let window, let scene = window.windowScene {
                // 用視窗自己所在的螢幕，不用 UIScreen.main
                let screen = scene.screen
                let origin = window.convert(CGPoint.zero, to: screen.coordinateSpace)
                fold = (screen.bounds.width / 2 - origin.x).rounded()
            }
            guard fold != last else { return }
            last = fold
            let onChange = onChange
            DispatchQueue.main.async { onChange?(fold) }
        }
    }
}

private enum ZoomSource: Hashable {
    case presenter, remoteInput
}

private enum PaywallSource: Identifiable {
    case presenter, remoteInput

    var id: Self { self }
}

/// 主畫面的橫幅卡片：跟簡報遙控一樣是 Presence Pro 的功能，用同樣的深色舞台。
private struct RemoteInputCard: View {
    var badge: String?

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "keyboard.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(LinearGradient.stageOrange, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("觸控板與鍵盤")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                Text("操作 Mac、直接打字")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.75))
            }
            Spacer(minLength: 4)
            if let badge {
                Text(badge)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(LinearGradient.stageOrange, in: Capsule())
            } else {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            ZStack {
                shape.fill(Color(red: 0.07, green: 0.075, blue: 0.09))
                shape.fill(RadialGradient(colors: [Color.orange.opacity(0.22), .clear], center: .trailing,
                                          startRadius: 0, endRadius: 220))
                shape.strokeBorder(.white.opacity(0.08), lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// 卡片按下時縮一點。
private struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pressScale(configuration.isPressed)
    }
}

/// 暫停或恢復自動鎖定與解鎖：一整列，看得出現在的狀態。
private struct PauseRow: View {
    let status: LinkStatus?
    /// 送出中：圖示換成轉圈。
    var busy = false
    let run: (LinkCommand) -> Void

    var body: some View {
        if let until = status?.pausedUntil, until > Date() {
            Button { run(.resume) } label: {
                row(symbol: "play.circle.fill", tint: .green, title: "恢復自動鎖定與解鎖",
                    detail: Text("暫停到 \(until.formatted(date: .omitted, time: .shortened))"), trailing: nil)
            }
            .buttonStyle(.plain)
        } else {
            Menu {
                Button("15 分鐘") { run(.pause(minutes: 15)) }
                Button("1 小時") { run(.pause(minutes: 60)) }
                Button("4 小時") { run(.pause(minutes: 240)) }
            } label: {
                row(symbol: "pause.circle.fill", tint: .secondary, title: "暫停自動鎖定與解鎖",
                    detail: Text("借別人用電腦、開會時"), trailing: "chevron.up.chevron.down")
            }
            .buttonStyle(.plain)
        }
    }

    private func row(symbol: String, tint: Color, title: LocalizedStringKey, detail: Text, trailing: String?) -> some View {
        HStack(spacing: 12) {
            ZStack {
                if busy {
                    ProgressView().transition(.opacity)
                } else {
                    Image(systemName: symbol)
                        .font(.title2)
                        .foregroundStyle(tint)
                        .transition(.opacity)
                }
            }
            .frame(width: 28, height: 28)
            .animation(Motion.state, value: busy)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                detail.font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let trailing {
                Image(systemName: trailing).font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.background.secondary, in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
    }
}

struct StatusCard: View {
    let status: LinkStatus?
    let connection: LinkCentral.State
    let lastUpdate: Date?
    /// 展開的大螢幕：狀態放大、置中，把卡片的高度用滿。
    var hero = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            statusRow
                .frame(maxHeight: hero ? .infinity : nil)
            // 新版 Mac 才會送；沒有就只有上面那一列
            if let mac = status?.mac, !mac.isEmpty {
                Divider().padding(.horizontal, 16)
                MacInfoRow(mac: mac, locked: status?.locked == true)
                    .transition(.opacity)
            }
        }
        .background(.background.secondary, in: .rect(cornerRadius: 20))
        .animation(Motion.state, value: status?.mac?.isEmpty)
    }

    private var statusRow: some View {
        let presence = status?.presence ?? .waiting
        // 一橫列：狀態只要瞄一眼。大螢幕改成直排置中
        let layout = hero ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            Image(systemName: presence.symbol)
                .font(.system(size: hero ? 44 : 24, weight: .medium))
                .foregroundStyle(presence.tint)
                .frame(width: hero ? 104 : 56, height: hero ? 104 : 56)
                .background(presence.tint.opacity(0.15), in: .circle)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: hero ? .center : .leading, spacing: hero ? 8 : 4) {
                Text(status?.displayHeadline ?? String(localized: "還沒連上 Mac"))
                    .font(hero ? .title2.weight(.semibold) : .headline)
                    .multilineTextAlignment(hero ? .center : .leading)
                    .contentTransition(.opacity)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if status?.locked == true {
                        Label("Mac 已鎖定", systemImage: "lock.fill")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.orange.opacity(0.15), in: .capsule)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                    }
                    Label(connection.title, systemImage: connection == .connected ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
                // 剛更新不用講，資料舊了才要提醒
                if let lastUpdate, Date().timeIntervalSince(lastUpdate) > 60 {
                    Text("更新於 \(lastUpdate.formatted(.relative(presentation: .named)))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if !hero { Spacer(minLength: 0) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: hero ? .center : .leading)
        .animation(Motion.state, value: status?.displayHeadline)
        .animation(Motion.state, value: status?.locked)
        .animation(Motion.state, value: connection)
    }
}

/// 配對的 Mac 的基本資訊：電量、今天在座多久、上次鎖定或解鎖。沒有的項目不顯示（桌機沒有電量）。
private struct MacInfoRow: View {
    let mac: MacInfo
    let locked: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if let battery = mac.battery {
                item(symbol: batterySymbol(battery), tint: battery <= 20 && mac.charging != true ? .red : .green,
                     value: Text(Double(battery) / 100, format: .percent),
                     label: mac.charging == true ? "充電中" : "電量")
            }
            if let seconds = mac.deskSecondsToday {
                item(symbol: "chair", tint: .blue,
                     value: Text(Duration.seconds(max(seconds, 0) / 60 * 60),
                                 format: .units(allowed: [.hours, .minutes], width: .narrow)),
                     label: "今天在座")
            }
            // 鎖著就看什麼時候鎖的，沒鎖就看什麼時候解鎖的
            if locked, let at = mac.lastLockedAt {
                item(symbol: "lock.fill", tint: .orange, value: Text(Self.clock(at)), label: "上次鎖定")
            } else if let at = mac.lastUnlockedAt ?? mac.lastLockedAt {
                item(symbol: mac.lastUnlockedAt == nil ? "lock.fill" : "lock.open.fill", tint: .orange, value: Text(Self.clock(at)),
                     label: mac.lastUnlockedAt == nil ? "上次鎖定" : "上次解鎖")
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 8)
        // numericText 要有動畫交易才會真的滾動數字
        .animation(Motion.state, value: mac)
        .animation(Motion.state, value: locked)
    }

    private func item(symbol: String, tint: Color, value: Text, label: LocalizedStringKey) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tint)
                .frame(height: 22)
            value
                .font(.headline)
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func batterySymbol(_ level: Int) -> String {
        if mac.charging == true { return "battery.100percent.bolt" }
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    /// 今天的只寫時間，更早的寫日期。
    private static func clock(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month().day())
    }
}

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
                proSection
                Section("配對的 Mac") {
                    LabeledContent("名稱", value: model.pairing?.macName ?? "—")
                    LabeledContent("連線", value: model.link.state.title)
                    Button("解除配對", role: .destructive) { confirmingUnpair = true }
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
                        Text("自動鎖定、有人手動解鎖、簡報快結束時通知你")
                    }
                }
                Section {
                    Picker("震動", selection: $haptics) {
                        Text("弱").tag(HapticStrength.weak)
                        Text("一般").tag(HapticStrength.normal)
                        Text("強").tag(HapticStrength.strong)
                    }
                } footer: {
                    Text("簡報翻頁、雷射筆和觸控板的震動強度")
                }
                if foldable {
                    Section {
                        Toggle("半開時保持螢幕開啟", isOn: $keepAwakeWhenHalfOpen)
                    } footer: {
                        Text("立在桌上隨時看得到 Mac 的狀態，比較耗電")
                    }
                }
                Section {
                    Link("隱私權政策", destination: LegalLinks.privacy)
                    Link("使用條款", destination: LegalLinks.terms)
                } header: {
                    Text("關於")
                } footer: {
                    Text("藍牙直連，指令全程加密。Siri、動作按鈕、控制中心也能鎖定 Mac。")
                }
            }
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
            if store.isPro {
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
                if let restoreMessage { Text(restoreMessage) }
                Text("簡報遙控、觸控板與鍵盤需要 Presence Pro，可以和家人共享")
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
