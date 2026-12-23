import PresenceLink
import SwiftUI

/// 主畫面：上面一大張是 Mac 的狀態，按鈕都在下面、拇指按得到的地方（觸控板、立即鎖定、簡報遙控）。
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
    /// 找不到配對時重新掃描 Mac 上的 QR code。
    @State private var scanning = false
    /// 按下、成功、失敗各震一下：手機在口袋裡按、沒看畫面也知道有沒有做成。
    @State private var presses = 0
    @State private var successCount = 0
    @State private var failures = 0
    /// 暫停或恢復送出中：那一列的圖示換成轉圈，再按不會重送。
    @State private var pausing = false
    /// 可用寬度夠排兩欄。
    @State private var wide = false
    /// 摺線在視窗裡的位置：兩欄的空隙要對準它。
    @State private var foldX: CGFloat?
    /// 把畫面的高度用滿：捲動區扣掉安全區域後的高度。
    @State private var viewportHeight: CGFloat = 0
    /// 有鉸鏈的裝置（iPhone Duo）。
    @State private var foldable = false
    /// 半開：畫面被摺線分成兩半。立在桌上時，看的那一半整面是狀態，手放的那一半是按鈕。
    @State private var folded = false
    /// 半開立在桌上當狀態牌時不讓螢幕熄掉。預設關：常亮比較耗電。
    @AppStorage("keepAwakeWhenHalfOpen") private var keepAwakeWhenHalfOpen = false
    /// 卡片放大成整個畫面、關掉時縮回卡片。
    @Namespace private var zoom
    @Environment(\.dynamicTypeSize) private var typeSize
    private var store: ProStore { .shared }
    /// 「立即鎖定」送出中、等 Mac 真的鎖上：卡片上的鎖頭換成轉圈。
    private var locking: Bool { model.lockCard.isBusy }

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
            .background { Palette.background.ignoresSafeArea() }
            .navigationTitle(model.pairing?.macName ?? "Presence")
            // 標題跟設定按鈕同一列，省下來的高度給狀態
            .toolbarTitleDisplayMode(foldable ? .automatic : .inlineLarge)
            .toolbar {
                Button("設定", systemImage: "gearshape") { showingSettings = true }
            }
            // 下拉更新只是看狀態：不轉圈、不留錯誤，連不上看狀態卡就知道。打開 App 的那一次在 `becameActive`
            .refreshable { await model.perform(.status, quiet: true) }
            .sheet(isPresented: $showingSettings) { SettingsView(model: model, foldable: foldable) }
            .sheet(isPresented: $scanning) { ScannerView { model.pair(with: $0) } }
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
            .sensoryFeedback(.impact(weight: .medium), trigger: presses)
            .sensoryFeedback(.success, trigger: successCount)
            .sensoryFeedback(.error, trigger: failures)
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
                        noticeCard
                        HStack(alignment: .top, spacing: 14) {
                            VStack(spacing: 14) {
                                statusCard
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
                    .padding()
                } else {
                    phone
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .padding(.bottom, 16)
                }
            }
            .animation(Motion.state, value: errorMessage)
            .animation(Motion.state, value: model.lockCard)
            .animation(Motion.state, value: model.notice)
            .animation(Motion.state, value: pausing)
            .animation(Motion.state, value: model.shown.status?.pausedUntil)
        }
    }

    /// 一般 iPhone：狀態吃掉剩下的高度，按鈕沉到下面。畫面太矮（iPhone SE）或用輔助字級時放不下大的狀態卡，
    /// 排成一列、整頁可以捲；輔助字級的卡片也改成一列一張，字才不會被切掉。
    @ViewBuilder
    private var phone: some View {
        let largeText = typeSize.isAccessibilitySize
        let hero = !largeText && !(1..<620).contains(viewportHeight)
        VStack(spacing: 14) {
            noticeCard
            StatusCard(content: status(error: errorMessage), hero: hero, act: resolve) {
                PauseRow(status: model.shown.status, busy: pausing) { run($0) }
            }
            if largeText {
                // 字大時一頁放不下，最常按的排最前面
                lockCard(banner: true)
                remoteInputCard
                presenterCard(banner: true)
            } else {
                remoteInputCard
                actionCards(fill: false)
            }
        }
        .frame(minHeight: largeText ? nil : max(viewportHeight - 24, 0))
    }

    /// 半開時看的那一半：整面都是狀態，像桌上的一塊牌子，走過瞄一眼就知道 Mac 鎖了沒。
    private var board: some View {
        statusCard
            .padding()
    }

    /// 半開時手放的那一半：只有按鈕，把這一半用滿。兩張大卡片吃掉剩下的高度，像筆電拿或像書本拿都是同一個排法。
    private var handHalf: some View {
        VStack(spacing: 14) {
            noticeCard
            actionCards(fill: true)
            remoteInputCard
            pauseRow
            errorText
        }
        .padding()
        .animation(Motion.state, value: errorMessage)
        .animation(Motion.state, value: model.lockCard)
        .animation(Motion.state, value: model.notice)
    }

    // MARK: 區塊

    private func status(error: String? = nil) -> StatusContent {
        StatusContent(shown: model.shown, freshness: model.freshness, hint: model.connectionHint, connection: model.link.state, error: error)
    }

    /// iPhone Duo 的狀態：整塊放大，暫停與錯誤另外放。
    private var statusCard: some View {
        StatusCard(content: status(), hero: true, act: resolve)
    }

    /// `fill`：把上層給的高度用滿（iPhone Duo）；不是的話只占自己需要的高度，剩下的留給狀態。
    private func actionCards(fill: Bool) -> some View {
        HStack(spacing: 12) {
            lockCard()
            presenterCard()
        }
        .fixedSize(horizontal: false, vertical: !fill)
    }

    private func lockCard(banner: Bool = false) -> some View {
        let card = model.lockCard
        return Button { lock() } label: {
            HomeCard(title: card.isLocked ? String(localized: "已鎖定") : String(localized: "立即鎖定"), detail: lockDetail(card),
                     symbol: lockSymbol(card), look: card.isLocked ? .done : .main, busy: card.isBusy, banner: banner)
        }
        .buttonStyle(CardPressStyle())
    }

    /// 平常寫 Mac 的名稱，在等就寫在等什麼，鎖好了寫時間。沒鎖上時這裡只講結果，原因寫在狀態卡（那裡才放得下）；
    /// 不確定有沒有鎖上時結果就是那句原因，不重複寫。
    private func lockDetail(_ card: LockCardState) -> String {
        switch card.phase {
        case .failed(.unsure): model.macName
        case .failed: String(localized: "沒有鎖上")
        case .idle, .sending, .searching, .confirming, .locked: card.detail(now: Date()) ?? model.macName
        }
    }

    private func lockSymbol(_ card: LockCardState) -> String {
        switch card.phase {
        case .locked: "checkmark"
        case .failed: "exclamationmark"
        case .idle, .sending, .searching, .confirming: "lock.fill"
        }
    }

    private func presenterCard(banner: Bool = false) -> some View {
        Button { openPresenter() } label: {
            HomeCard(title: String(localized: "簡報遙控"), detail: String(localized: "翻頁、計時"), symbol: "play.rectangle.fill", look: .stage,
                     badge: store.showsBadge ? "PRO" : nil, banner: banner)
        }
        .buttonStyle(CardPressStyle())
        .matchedTransitionSource(id: ZoomSource.presenter, in: zoom) { $0.clipShape(.rect(cornerRadius: 26)) }
    }

    private var remoteInputCard: some View {
        Button { openRemoteInput() } label: {
            HomeCard(title: String(localized: "觸控板與鍵盤"), detail: String(localized: "操作 Mac、直接打字"), symbol: "keyboard.fill", look: .stage,
                     badge: store.showsBadge ? "PRO" : nil, banner: true)
        }
        .buttonStyle(CardPressStyle())
        .matchedTransitionSource(id: ZoomSource.remoteInput, in: zoom) { $0.clipShape(.rect(cornerRadius: 26)) }
    }

    private var pauseRow: some View {
        PauseRow(status: model.shown.status, look: .card, busy: pausing) { run($0) }
    }

    @ViewBuilder
    private var noticeCard: some View {
        if let notice = model.notice {
            NoticeCard(notice: notice) { model.dismissNotice() }
                .transition(.appear)
        }
    }

    /// 沒鎖上的原因，或其他動作的錯誤。連不上的原因狀態卡已經在說了，不要同一件事講兩次。
    private var errorMessage: String? {
        let explained = model.connectionHint != nil
        guard case .failed(let failure) = model.lockCard.phase else { return explained ? nil : model.lastError }
        if explained, case .notSent = failure { return nil }
        return failure.message
    }

    /// iPhone Duo：狀態在另一半螢幕，錯誤放在按鈕這一邊。
    @ViewBuilder
    private var errorText: some View {
        if let error = errorMessage {
            WordText(error).font(.callout).foregroundStyle(Palette.error).multilineTextAlignment(.center)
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
        presses += 1
        Task {
            if case .success(let status) = await model.perform(command), status.refusal == nil { successCount += 1 } else { failures += 1 }
            pausing = false
        }
    }

    private func lock() {
        guard !locking else { return }
        presses += 1
        Task {
            switch await model.lock() {
            case .locked: successCount += 1
            case .failed: failures += 1
            // 等到一半換了配對
            case .idle, .sending, .searching, .confirming: break
            }
        }
    }

    /// 連不上時狀態卡上的那顆按鈕。
    private func resolve(_ action: ConnectionHint.Action) {
        switch action {
        case .reconnect:
            presses += 1
            model.link.repair()
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        case .rescan:
            scanning = true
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
