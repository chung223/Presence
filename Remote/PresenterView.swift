import PresenceLink
import SwiftUI

/// 簡報遙控：像簡報筆一樣翻頁。打開時 Mac 暫停自動鎖定，鎖定畫面與動態島也有翻頁按鈕；關掉就恢復。
///
/// 一律用深色：會議室多半關燈，亮白的手機畫面很刺眼，也會被台下看見。
struct PresenterView: View {
    let model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var openedAt = Date()
    @State private var taps = 0
    @State private var failures = 0
    @State private var alerts = 0
    @State private var nextDone = 0
    @State private var previousDone = 0
    @State private var jumping = false
    @State private var tool: Tool = Tool.demo ?? .slides
    /// 兩欄版面（iPhone Duo 全開）右欄指示板的工具：只有雷射筆、聚光燈、螢光筆，翻頁永遠在左欄。
    @State private var boardTool: Tool = Tool.demo ?? .laser
    /// 簡報畫面內容區的寬度，用來決定要不要排成兩欄。
    @State private var stageWidth: CGFloat = 0
    /// 整個視窗的水平中線（視窗座標）。iPhone Duo 全開時摺線就在這裡；直排工具列在一側，內容區的中線會偏開。
    @State private var foldX: CGFloat?
    @State private var pointerTouches = 0
    /// 跟觸控板共用的震動強度（設定頁或觸控板的選單裡選）。失敗與倒數提醒不跟著變：那是一定要注意到的。
    @AppStorage("trackpadHaptics") private var haptics = HapticStrength.normal
    /// 翻頁時加一：手機上畫的螢光筆線跟 Mac 一樣馬上清掉。
    @State private var inkReset = 0
    @GestureState private var padPressed = false
    /// 計時跟按鈕放在一起（沒有折線）；iPhone Duo 半開時是 false，計時在折線另一邊。
    @State private var infoStacked = true
    /// 系統把工具列排成直的（iPhone Duo）。一般 iPhone 沒有直排工具列，維持原本的版面。
    @State private var verticalBar = false

    private static let lengths = [10, 15, 20, 30, 45, 60]

    /// 投影現在應該是黑的。
    private var blanked: Bool { model.blanked }

    var body: some View {
        let status = model.link.status
        // 藍牙斷一下正在連回來時也算連著：按鈕不要一下子變灰又亮回來
        let connected = model.link.usable
        let ready = model.presenterReady
        let endsAt = status?.presenter == .presenting ? status?.presentationEndsAt : nil

        NavigationStack {
            stage(status: status, connected: connected, ready: ready)
                .toolbar { if verticalBar { toolbar(status: status, ready: ready) } }
                .toolbarVisibility(verticalBar ? .automatic : .hidden, for: .navigationBar)
                .background {
                    if #available(iOS 27.1, *) { VerticalBarReader { verticalBar = $0 } }
                }
        }
        // 摺線在整個螢幕的正中央；App 的視窗不含右側那條系統欄，所以不能拿視窗的中線當摺線（實測差 42 點）
        .background { FoldReader { foldX = $0 } }
        .preferredColorScheme(.dark)
        // 深色畫面上的按鈕用白的，不跟著 App 的霧藍
        .tint(.white)
        .animation(Motion.state, value: twoColumns)
        // 摺起來或打開時正在指的話，指示板整個換掉，手勢不會送結束：這裡補送，不要留一個紅點卡在投影上
        .onChange(of: twoColumns) { model.endPointer() }
        .animation(Motion.quick, value: boardTool)
        .animation(Motion.quick, value: model.lastError)
        .animation(Motion.state, value: ready)
        .animation(Motion.state, value: blanked)
        .sensoryFeedback(.impact(flexibility: .solid, intensity: haptics.pageTurnIntensity), trigger: taps)
        .sensoryFeedback(.error, trigger: failures)
        .sensoryFeedback(.impact(weight: haptics == .strong ? .medium : .light, intensity: haptics.tapStyles.intensity), trigger: pointerTouches)
        .animation(Motion.quick, value: tool)
        .sensoryFeedback(.warning, trigger: alerts)
        .sheet(isPresented: $jumping) {
            JumpSheet { slide in
                taps += 1
                inkReset += 1
                Task { if await model.goToSlide(slide) == .failed { failures += 1 } }
            }
        }
        // 剩 5 分鐘、時間到時在手上震一下（App 在前景時系統不顯示通知）
        .task(id: endsAt) {
            guard let endsAt else { return }
            for offset in [-300.0, 0] {
                let wait = endsAt.addingTimeInterval(offset).timeIntervalSinceNow
                guard wait > 0 else { continue }
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
                alerts += 1
            }
        }
        .onAppear {
            // 簡報中手機不要自動鎖定；鎖了也還有鎖定畫面的翻頁按鈕
            UIApplication.shared.isIdleTimerDisabled = true
            // 主畫面的錯誤不要帶進來
            model.clearError()
            Task { await model.setPresentation(true) }
        }
        .onDisappear {
            model.endPointer()
            UIApplication.shared.isIdleTimerDisabled = false
            // 這個畫面的錯誤也不要帶回主畫面
            model.clearError()
            Task { await model.setPresentation(false) }
        }
        #if DEBUG
        // 宣傳影片：字幕、自動翻頁、結尾畫面（簡報畫面蓋在主畫面上，主畫面的字幕和結尾看不到）
        .overlay(alignment: .top) { DemoCaption(text: model.demoCaption, top: true) }
        .overlay { if model.demoEndCard { DemoEndCard().environment(\.colorScheme, .light) } }
        .animation(.easeInOut(duration: 0.6), value: model.demoEndCard)
        .onChange(of: model.demoSlideTick) {
            taps += 1
            nextDone += 1
        }
        #endif
    }

    /// 翻頁區與工具。
    ///
    /// 一般 iPhone：結束、計時、演講長度在上面一列，開始／黑畫面／跳頁／結束播放是最下面四個有字的按鈕。
    ///
    /// iPhone Duo（工具列是直的）：結束、演講長度和開始／黑畫面／跳頁／結束播放放在系統工具列，
    /// 系統把它們排到側邊，翻頁區可以用滿整個高度。半開時用疊放排列（overlay）把計時與按鈕分在折線兩邊，
    /// 按鈕不會被折線切過：像書本拿著時按鈕在右半邊（拇指按得到），立在桌上時計時在上半部（遠處看得到）、
    /// 按鈕在下半部。合上或全開時兩者疊在一起，按鈕那層自己帶計時。
    ///
    /// 全開攤平（內容區夠寬）時排成兩欄：左欄翻頁、右欄指示板，不用切換工具（`twoColumns`）。
    @ViewBuilder
    private func stage(status: LinkStatus?, connected: Bool, ready: Bool) -> some View {
        Group {
            if #available(iOS 27.1, *), verticalBar {
                ArrangementView {
                    VStack(spacing: 14) {
                        if infoStacked { info(status: status, connected: connected, large: false) }
                        if twoColumns { columns(ready: ready) } else { controls(ready: ready) }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stageWidth = $0 }
                    .background { ArrangementReader { infoStacked = $0 } }
                } secondary: {
                    if infoStacked {
                        Color.clear.allowsHitTesting(false)
                    } else {
                        info(status: status, connected: connected, large: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .arrangementViewStyle(.overlay)
            } else {
                VStack(spacing: 14) {
                    topRow(status: status, connected: connected)
                    notice(status: status, connected: connected)
                    controls(ready: ready)
                    HStack(spacing: 10) {
                        tile(title: "開始播放", symbol: "play.fill") { send(.start) }
                        tile(title: blankTitle, symbol: blanked ? "eye.fill" : "eye.slash.fill",
                             lit: blanked) { send(.blank) }
                        tile(title: "跳頁", symbol: "number") { jumping = true }
                        // 結束播放放最右邊，跟最常按的分開
                        tile(title: "結束播放", symbol: "stop.fill") { send(.end) }
                    }
                    .disabled(!ready)
                    .opacity(ready ? 1 : 0.4)
                    .cappedTypeSize()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .background { StageBackground() }
    }

    /// 計時、連線狀態，以及還不能翻頁或按鍵會送錯地方時的提醒。
    private func info(status: LinkStatus?, connected: Bool, large: Bool) -> some View {
        VStack(spacing: 14) {
            header(status: status, connected: connected, large: large)
            notice(status: status, connected: connected)
        }
    }

    @ViewBuilder
    private func notice(status: LinkStatus?, connected: Bool) -> some View {
        if let message = guidance(status) ?? model.lastError ?? wrongApp(status) {
            Notice(message: message)
                .transition(.appear)
        }
    }

    /// 一般 iPhone 最上面一列：結束、計時、演講長度。
    private func topRow(status: LinkStatus?, connected: Bool) -> some View {
        let presenting = status?.presenter == .presenting
        let minutes = presenting ? status?.presentationMinutes : nil
        return HStack {
            Button { close() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("結束簡報")

            Spacer()
            header(status: status, connected: connected, large: false)
            Spacer()

            Menu { lengthMenu(minutes: minutes) } label: {
                Image(systemName: "timer").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("演講長度")
            .disabled(!presenting)
        }
        .padding(.top, 4)
        .cappedTypeSize()
    }

    /// `lit`：亮起的狀態（黑畫面中），用陶土色底、黑字。
    private func tile(title: LocalizedStringKey, symbol: String, lit: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                Text(title).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(lit ? Color.black : Color.white)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background {
                if lit {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Palette.stageGradient)
                } else {
                    Card(radius: 20)
                }
            }
        }
        .buttonStyle(PadStyle())
        .accessibilityAddTraits(lit ? .isSelected : [])
    }

    @ViewBuilder
    private func lengthMenu(minutes: Int?) -> some View {
        Picker("演講長度", selection: Binding(
            get: { minutes },
            set: { value in Task { await model.setPresentationTimer(minutes: value) } }
        )) {
            Text("不限時間").tag(Int?.none)
            ForEach(Self.lengths, id: \.self) { Text("\($0) 分鐘").tag(Int?.some($0)) }
        }
        Divider()
        Button("重新計時", systemImage: "arrow.counterclockwise") {
            Task { await model.setPresentationTimer(minutes: minutes, restart: true) }
        }
    }

    private func controls(ready: Bool) -> some View {
        Group {
            // 雷射筆、聚光燈、螢光筆要 Mac 0.3 以後；舊版 Mac 只有翻頁
            let tools: [Tool] = model.highlighterAvailable ? Tool.allCases
                : model.pointerAvailable ? [.slides, .laser, .spotlight] : [.slides]
            if tools.count > 1 {
                ToolPicker(tools: tools, tool: $tool)
            }
            let tool = tools.contains(tool) ? tool : .slides
            if tool == .slides {
                slidesPad
            } else {
                pointerPad(mode: tool.pointerMode)
                HStack(spacing: 10) {
                    Button { send(.previous) } label: { TurnButton(title: "上一頁", symbol: "chevron.backward") }
                    Button { send(.next) } label: { TurnButton(title: "下一頁", symbol: "chevron.forward", prominent: true) }
                }
                .buttonStyle(PadStyle())
            }

            volumeBar
        }
        .disabled(!ready)
        .opacity(ready ? 1 : 0.4)
        .cappedTypeSize()
    }

    /// iPhone Duo 全開攤平：直排工具列、沒有被折線分成兩半、內容區夠寬，而且 Mac 支援指示。
    /// 一般 iPhone（沒有直排工具列，橫拿也一樣）、Duo 外螢幕（太窄）、半開都維持原本的版面。
    private var twoColumns: Bool {
        verticalBar && infoStacked && stageWidth >= 700 && model.pointerAvailable
    }

    /// 兩欄：左欄翻頁（跟翻頁分頁一樣），右欄指示板（手指放上去就指，放開就收）與音量。
    /// 兩欄的空隙對準摺線，可以按的東西不壓在摺線上。
    private func columns(ready: Bool) -> some View {
        let tools: [Tool] = model.highlighterAvailable ? [.laser, .spotlight, .highlighter] : [.laser, .spotlight]
        let board = tools.contains(boardTool) ? boardTool : .laser
        return GeometryReader { geo in
            let split = Self.split(width: geo.size.width, minX: geo.frame(in: .global).minX, fold: foldX)
            HStack(spacing: split.gap) {
                VStack(spacing: 14) { slidesPad }
                    .frame(width: split.left)
                VStack(spacing: 14) {
                    ToolPicker(tools: tools, tool: $boardTool)
                    pointerPad(mode: board.pointerMode)
                    volumeBar
                }
                .frame(width: split.right)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .disabled(!ready)
        .opacity(ready ? 1 : 0.4)
        .cappedTypeSize()
    }

    /// 兩欄的寬度：空隙中央對準摺線，左右各留 12 點。摺線量不到、或偏得不合理時就平分。
    static func split(width: CGFloat, minX: CGFloat, fold: CGFloat?) -> (left: CGFloat, right: CGFloat, gap: CGFloat) {
        let gap: CGFloat = 24
        var center = width / 2
        if let fold {
            let local = fold - minX
            if local > width * 0.35, local < width * 0.65 { center = local }
        }
        return (max(0, center - gap / 2), max(0, width - center - gap / 2), gap)
    }

    /// 「下一頁」大觸控區與「上一頁」那一列。
    /// 點一下下一頁，也可以像翻書一樣滑：向左滑下一頁、向右滑上一頁。
    /// 點和滑用同一個手勢判斷；用 Button 加滑動手勢的話，滑一下會被當成點一下再滑一下，翻兩頁。
    @ViewBuilder
    private var slidesPad: some View {
        NextPad(done: nextDone)
            .foregroundStyle(.white)
            .pressScale(padPressed)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($padPressed) { _, pressed, _ in pressed = true }
                .onEnded { value in
                    let dx = value.translation.width, dy = value.translation.height
                    if abs(dx) > 40, abs(dx) > abs(dy) {
                        send(dx < 0 ? .next : .previous)
                    } else if hypot(dx, dy) < 20 {
                        send(.next)
                    }
                })
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { send(.next) }

        Button { send(.previous) } label: { PreviousBar(done: previousDone) }
            .buttonStyle(PadStyle())
    }

    private func pointerPad(mode: PointerUpdate.Mode) -> some View {
        PointerPad(mode: mode, aspect: model.pointerAspect, inkReset: inkReset) { x, y, began in
            if began { pointerTouches += 1 }
            model.movePointer(mode, x: x, y: y, began: began)
        } end: {
            model.endPointer()
        }
    }

    /// Mac 0.3 以後、允許簡報遙控時才有。
    @ViewBuilder
    private var volumeBar: some View {
        if let volume = model.macVolume {
            VolumeBar(volume: volume) { level in
                model.setVolume(level)
            } mute: { muted in
                taps += 1
                Task { if await !model.changeVolume(.mute(muted)) { failures += 1 } }
            }
        }
    }

    /// 自訂畫面放不進直排的工具列，所以計時與連線狀態留在畫面裡。`large` 是折線另一邊的半個螢幕，
    /// 立在講台上時要從遠處看得到。
    private func header(status: LinkStatus?, connected: Bool, large: Bool) -> some View {
        let presenting = status?.presenter == .presenting
        let start = presenting ? status?.presentationStartedAt ?? openedAt : openedAt
        let minutes = presenting ? status?.presentationMinutes : nil
        return VStack(spacing: large ? 8 : 2) {
            PresentationClock(start: start, minutes: minutes, size: large ? 76 : 30)
            HStack(spacing: 6) {
                Circle()
                    .fill(connected ? Palette.near : Palette.warn)
                    .frame(width: 7, height: 7)
                // 沒連著就沒有在控制什麼，只寫 Mac 的名稱
                Text((connected ? status?.frontApp : nil).map { String(localized: "正在控制「\($0)」") } ?? model.pairing?.macName ?? "Mac")
                    .lineLimit(1)
            }
            .font(large ? .body : .caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityValue(connected ? Text("已連線") : Text("未連線"))
        }
    }

    /// 每個按鈕都有標題與圖示：直排時系統只顯示圖示，放不下時收進溢出選單（顯示標題）。
    /// 簡報中最常按的黑畫面、跳頁最後才收；開始與結束播放各只按一次，先收。
    @ToolbarContentBuilder
    private func toolbar(status: LinkStatus?, ready: Bool) -> some ToolbarContent {
        let presenting = status?.presenter == .presenting
        let minutes = presenting ? status?.presentationMinutes : nil

        ToolbarItem(placement: .cancellationAction) {
            Button("結束簡報", systemImage: "xmark") { close() }
        }

        ToolbarItem(placement: .primaryAction) {
            Menu { lengthMenu(minutes: minutes) } label: {
                Label("演講長度", systemImage: "timer")
            }
            .disabled(!presenting)
        }

        // 結束播放排在最後（最遠的一端），跟黑畫面、跳頁分開
        if #available(iOS 27, *) {
            startItem(ready: ready).visibilityPriority(.low)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            showItems(ready: ready).visibilityPriority(.high)
            endItem(ready: ready).visibilityPriority(.low)
        } else {
            startItem(ready: ready)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            showItems(ready: ready)
            endItem(ready: ready)
        }
    }

    /// 黑畫面按鈕的字。明寫成 `LocalizedStringKey`：三元運算子可能被推成 String，就不會翻譯。
    private var blankTitle: LocalizedStringKey {
        blanked ? LocalizedStringKey("恢復畫面") : LocalizedStringKey("黑畫面")
    }

    private func startItem(ready: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            Button("開始播放", systemImage: "play.fill") { send(.start) }.disabled(!ready)
        }
    }

    private func endItem(ready: Bool) -> some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            Button("結束播放", systemImage: "stop.fill") { send(.end) }.disabled(!ready)
        }
    }

    private func showItems(ready: Bool) -> some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            Button(blankTitle, systemImage: blanked ? "eye.fill" : "eye.slash.fill") { send(.blank) }
                .disabled(!ready)
            Button("跳頁", systemImage: "number") { jumping = true }.disabled(!ready)
        }
    }

    /// 還不能翻頁時的說明。連線中（或連上了但狀態還沒到）不要先說連不上或要更新；
    /// 收到狀態、裡面沒有簡報遙控的欄位，才是 Mac 上的 Presence 太舊。
    private func guidance(_ status: LinkStatus?) -> String? {
        // 藍牙斷一下正在連回來：按鈕都還能按，不用說
        if !model.link.usable {
            switch model.link.state {
            case .connected: break
            // 知道原因、或找了一陣子還找不到，就說那件事，跟主畫面同一句；一直寫連線中，台上的人會空等。
            // idle 是兩次重連之間的一瞬間，歸到連線中，提示才不會來回跳
            case .idle, .searching, .connecting: return model.connectionHint?.title ?? String(localized: "正在連線到 Mac…")
            // 講出是藍牙的問題（藍牙沒有開啟、沒有藍牙權限）
            case .bluetoothOff, .unauthorized: return model.link.state.title
            case .notPaired: return String(localized: "連不上 Mac")
            }
        }
        guard let status else { return String(localized: "正在連線到 Mac…") }
        switch status.presenter {
        case nil: return String(localized: "請更新 Mac 上的 Presence")
        case .disabled: return CommandRefusal.presenterNotAllowed.message
        case .enabled, .presenting: return nil
        }
    }

    /// X：直接關（回主畫面的唯一出口；結束簡報不會遺失資料，誤按了再點一次卡片就回來）。
    private func close() {
        dismiss()
    }

    /// Mac 最前面不是簡報 App 時提醒：按鍵會送到那個 App。
    private func wrongApp(_ status: LinkStatus?) -> String? {
        guard status?.frontAppPresents == false, let app = status?.frontApp else { return nil }
        return String(localized: "翻頁會送到「\(app)」，請先切回簡報")
    }

    private func send(_ action: PresenterAction) {
        taps += 1
        inkReset += 1
        Task {
            switch (await model.present(action), action) {
            case (.failed, _): failures += 1
            case (.done, .next): nextDone += 1
            case (.done, .previous): previousDone += 1
            // 斷線中前一筆還在等，這次沒有送：不播翻頁的動畫
            case (.done, _), (.alreadyWaiting, _): break
            }
        }
    }
}

// MARK: - 元件

/// 有設演講長度就倒數（剩 5 分鐘變赭黃、超時變磚紅並顯示超過多久），沒設就顯示講了多久。
private struct PresentationClock: View {
    let start: Date
    let minutes: Int?
    var size: CGFloat = 30

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            let remaining = minutes.map { start.addingTimeInterval(TimeInterval($0 * 60)).timeIntervalSince(now) }
            let (text, color): (String, Color) = switch remaining {
            case nil: (Self.format(now.timeIntervalSince(start)), .primary)
            case let r? where r < 0: ("+" + Self.format(-r), Palette.error)
            case let r? where r <= 300: (Self.format(r), Palette.warn)
            case let r?: (Self.format(r), .primary)
            }
            Text(text)
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .accessibilityLabel(minutes == nil ? Text("簡報時間") : Text("剩餘時間"))
                .accessibilityValue(text)
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// 有沒有直排的工具列：iPhone Duo 有，一般 iPhone 是 nil。
@available(iOS 27.1, *)
private struct VerticalBarReader: View {
    @Environment(\.toolbarVerticalEdge) private var edge
    let changed: (Bool) -> Void

    var body: some View {
        Color.clear.onChange(of: edge, initial: true) { changed(edge != nil) }
    }
}

/// 讀疊放排列的層次：按鈕那層疊在計時上面（大於 0）表示沒有折線分開兩邊。
@available(iOS 27.1, *)
struct ArrangementReader: View {
    @Environment(\.overlayArrangementZIndex) private var zIndex
    let stacked: (Bool) -> Void

    var body: some View {
        Color.clear.onChange(of: zIndex, initial: true) { stacked(zIndex > 0) }
    }
}

/// 主要的翻頁區：整塊都能按，Mac 翻頁成功時箭頭動一下。
private struct NextPad: View {
    let done: Int

    var body: some View {
        // iPhone Duo 立在桌上時按鈕只有下半個螢幕：圓鈕跟著高度縮小，太矮就省掉說明，不擠到工具列底下
        GeometryReader { geo in
            let circle = min(128, geo.size.height * 0.45)
            let roomy = geo.size.height >= 220
            VStack(spacing: roomy ? 22 : 10) {
                ZStack {
                    Circle()
                        .fill(Palette.stageGradient)
                        .shadow(color: Palette.clay.opacity(0.35), radius: circle * 0.18, y: circle * 0.06)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: circle * 0.4, weight: .bold))
                        .foregroundStyle(.white)
                        .symbolEffect(.wiggle.forward, value: done)
                }
                .frame(width: circle, height: circle)

                VStack(spacing: 6) {
                    Text("下一頁").font(.title2.weight(.bold))
                    if roomy {
                        Text("點一下，或向左滑").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Card(radius: 36))
        .contentShape(.rect(cornerRadius: 36))
    }
}

private struct PreviousBar: View {
    let done: Int

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "chevron.backward")
                .font(.system(size: 20, weight: .bold))
                .symbolEffect(.wiggle.backward, value: done)
                .frame(width: 44, height: 44)
                .background(Circle().fill(.white.opacity(0.12)))
            Text("上一頁").font(.headline)
            Spacer()
            Text("或向右滑").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 72)
        .background(Card(radius: 24))
        .contentShape(.rect(cornerRadius: 24))
    }
}

/// 問答時跳到某一頁：輸入頁碼後 Mac 會打頁碼再按 Return。
private struct JumpSheet: View {
    let go: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var digits = ""

    var body: some View {
        VStack(spacing: 18) {
            Text("跳到第幾頁").font(.headline).foregroundStyle(.secondary)
            Text(digits.isEmpty ? "–" : digits)
                .font(.system(size: 56, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(height: 64)
                .contentTransition(.numericText())
                .animation(Motion.quick, value: digits)

            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach([["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"]], id: \.self) { row in
                    GridRow { ForEach(row, id: \.self) { key($0) } }
                }
                GridRow {
                    keyButton(Image(systemName: "delete.backward"), label: Text("刪除")) { digits = String(digits.dropLast()) }
                    key("0")
                    Button {
                        guard let slide = Int(digits), slide > 0 else { return }
                        go(slide)
                        dismiss()
                    } label: {
                        Text("前往")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 60)
                            .background(Palette.stageGradient, in: .rect(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(PadStyle())
                    .disabled(Int(digits) ?? 0 < 1)
                    .opacity(Int(digits) ?? 0 < 1 ? 0.4 : 1)
                }
            }
        }
        .padding(24)
        .presentationDetents([.height(520)])
        .presentationBackground { Palette.card.environment(\.colorScheme, .dark) }
        .preferredColorScheme(.dark)
    }

    private func key(_ digit: String) -> some View {
        keyButton(Text(verbatim: digit), label: Text(verbatim: digit)) {
            if digits.count < 4 { digits = digits == "0" ? digit : digits + digit }
        }
    }

    private func keyButton(_ content: some View, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 60)
                .background(Card(radius: 18))
        }
        .buttonStyle(PadStyle())
        .accessibilityLabel(label)
    }
}

/// 深色半透明的卡片底。打開「增加對比」時邊框會自己加深。
struct Card: View {
    let radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(.white.opacity(0.07))
            .cardBorder(cornerRadius: radius)
    }
}

extension View {
    /// 簡報與觸控板的畫面不能捲動，字放得太大會把按鍵擠出去：字級最多到「特大」，再上去的輔助字級不跟。
    /// 這些按鍵本身就很大，也都有圖示。
    func cappedTypeSize() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

/// 按下時縮一點。
struct PadStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .pressScale(configuration.isPressed)
    }
}

private struct Notice: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warn)
            WordText(message).font(.footnote)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.warn.opacity(0.14)))
    }
}

/// 近乎全黑，底部透一點陶土色的光，呼應翻頁按鈕。付費畫面也用這個底。
struct StageBackground: View {
    var body: some View {
        ZStack {
            Palette.background
            RadialGradient(colors: [Palette.stageGlow, .clear], center: .bottom, startRadius: 0, endRadius: 520)
        }
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
    }
}

// MARK: - 雷射筆與聚光燈

private enum Tool: Hashable, CaseIterable {
    case slides, laser, spotlight, highlighter

    var title: LocalizedStringKey {
        switch self {
        case .slides: "翻頁"
        case .laser: "雷射筆"
        case .spotlight: "聚光燈"
        case .highlighter: "螢光筆"
        }
    }

    var pointerMode: PointerUpdate.Mode {
        switch self {
        case .laser: .laser
        case .highlighter: .highlighter
        default: .spotlight
        }
    }

    /// 截圖用：-PresenceDemoTool laser|spotlight|highlighter
    static var demo: Tool? {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "PresenceDemoTool") {
        case "laser": return .laser
        case "spotlight": return .spotlight
        case "highlighter": return .highlighter
        default: break
        }
        #endif
        return nil
    }

    var symbol: String {
        switch self {
        case .slides: "hand.tap.fill"
        case .laser: "dot.circle.and.hand.point.up.left.fill"
        case .spotlight: "flashlight.on.fill"
        case .highlighter: "highlighter"
        }
    }
}

/// 翻頁、雷射筆、聚光燈、螢光筆選一個；選到的是陶土色。
/// 四個並排時圖示放上面、字放下面：日文的「スポットライト」跟圖示擺一行放不下。
private struct ToolPicker: View {
    let tools: [Tool]
    @Binding var tool: Tool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tools, id: \.self) { item in
                let selected = item == tool
                Button { tool = item } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol).font(.system(size: 16, weight: .semibold))
                        Text(item.title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(selected ? Color.black : Color.white.opacity(0.75))
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background {
                        if selected { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.stageGradient) }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white.opacity(0.08)))
    }
}

/// 雷射筆的觸控區：形狀跟 Mac 上播放簡報的螢幕一樣，手指按在哪裡，紅點（或聚光燈、螢光筆）就出現在投影畫面上的同一個位置。
private struct PointerPad: View {
    let mode: PointerUpdate.Mode
    let aspect: Double
    /// 翻頁時加一，清掉手機上畫的螢光筆線。
    let inkReset: Int
    /// x、y 是 0～1；began 是剛按下。
    let move: (Double, Double, Bool) -> Void
    let end: () -> Void
    @State private var touch: CGPoint?
    /// 手勢被打斷（來電、切到別的 App）時不會有 `onEnded`，只有這個會變回 false。
    @GestureState private var touching = false
    /// 螢光筆：手機上也畫出自己畫的線（0～1 的位置），跟 Mac 一樣最後一筆畫完 4 秒後淡掉。
    @State private var ink: [[CGPoint]] = []
    @State private var inkOpacity = 1.0
    @State private var inkFade: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            let size = fitted(in: geo.size)
            ZStack {
                Card(radius: 22)
                if mode == .highlighter {
                    Path { path in
                        for stroke in ink {
                            path.addLines(stroke.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) })
                        }
                    }
                    .stroke(Color(red: 1, green: 0.8, blue: 0),
                            style: StrokeStyle(lineWidth: max(4, size.height * 0.02), lineCap: .round, lineJoin: .round))
                    .opacity(0.68 * inkOpacity)
                }
                if let touch {
                    indicator.position(x: touch.x * size.width, y: touch.y * size.height)
                } else if ink.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: symbol)
                            .font(.system(size: 34))
                            .foregroundStyle(Palette.leaving)
                        Text(hint)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($touching) { _, touching, _ in touching = true }
                .onChanged { value in
                    let point = CGPoint(x: min(max(value.location.x / size.width, 0), 1),
                                        y: min(max(value.location.y / size.height, 0), 1))
                    let began = touch == nil
                    touch = point
                    if mode == .highlighter { addInk(point, began: began) }
                    move(point.x, point.y, began)
                }
                .onEnded { _ in finish() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: touching) { _, touching in if !touching { finish() } }
        // 按著的時候整塊被換掉（換工具、Mac 不再支援）
        .onDisappear { finish() }
        .onChange(of: inkReset) { clearInk() }
        .onChange(of: mode) { clearInk() }
        .accessibilityElement()
        .accessibilityLabel(label)
        // 開著旁白時手指的移動平常會被旁白收走：點兩下之後就直接交給這一塊
        .accessibilityDirectTouch(true, options: .requiresActivation)
    }

    private var symbol: String {
        switch mode {
        case .laser: "dot.circle.and.hand.point.up.left.fill"
        case .highlighter: "highlighter"
        default: "flashlight.on.fill"
        }
    }

    private var hint: LocalizedStringKey {
        switch mode {
        case .laser: "按住移動，紅點跟著走"
        case .highlighter: "用手指畫線，幾秒後消失"
        default: "按住移動，聚光燈跟著走"
        }
    }

    private var label: Text {
        switch mode {
        case .laser: Text("雷射筆觸控區")
        case .highlighter: Text("螢光筆觸控區")
        default: Text("聚光燈觸控區")
        }
    }

    /// 手指離開：正常放開、被打斷、整塊不見了都會來，只做一次。
    private func finish() {
        guard touch != nil else { return }
        touch = nil
        if mode == .highlighter { fadeInkLater() }
        end()
    }

    private func addInk(_ point: CGPoint, began: Bool) {
        inkFade?.cancel()
        inkOpacity = 1
        if began || ink.isEmpty {
            ink.append([point])
        } else {
            ink[ink.count - 1].append(point)
        }
    }

    private func fadeInkLater() {
        inkFade?.cancel()
        inkFade = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.8)) { inkOpacity = 0 }
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            clearInk()
        }
    }

    private func clearInk() {
        inkFade?.cancel()
        ink = []
        inkOpacity = 1
    }

    /// 在可用的空間裡放下跟螢幕一樣比例、最大的長方形。
    private func fitted(in space: CGSize) -> CGSize {
        let ratio = max(0.5, min(aspect, 3))
        let width = min(space.width, space.height * ratio)
        return CGSize(width: width, height: width / ratio)
    }

    @ViewBuilder private var indicator: some View {
        switch mode {
        case .laser:
            Circle()
                .fill(Color(red: 1, green: 0.16, blue: 0.1))
                .frame(width: 22, height: 22)
                .shadow(color: .red, radius: 10)
        case .highlighter:
            Circle()
                .fill(Color(red: 1, green: 0.8, blue: 0))
                .frame(width: 14, height: 14)
        default:
            Circle()
                .strokeBorder(.white.opacity(0.8), lineWidth: 2)
                .frame(width: 76, height: 76)
        }
    }
}

// MARK: - 音量

/// Mac 的音量（簡報裡的影片太大聲或太小聲時）：拖拉調整，點喇叭靜音。
/// 聲音輸出不能從 Mac 調（例如接 HDMI 的電視）時只顯示說明。
private struct VolumeBar: View {
    let volume: MacVolume
    let set: (Double) -> Void
    let mute: (Bool) -> Void
    /// 手指拉到的位置與時間：最後一次拉動後 1.5 秒內顯示這個，不要被 Mac 回報的中間值拉回去；之後一律顯示 Mac 的音量。
    /// 不靠 Slider 的 onEditingChanged 判斷放開：那樣做時實測放開後音量條一直停在手指的位置，Mac 的音量變了也不動（2026-10-17）。
    @State private var dragged: (level: Double, at: Date)?

    var body: some View {
        let level = dragged.flatMap { Date().timeIntervalSince($0.at) < 1.5 ? $0.level : nil } ?? volume.level
        let silent = volume.muted || level == 0
        HStack(spacing: 12) {
            Button { mute(!volume.muted) } label: {
                Image(systemName: silent ? "speaker.slash.fill" : "speaker.wave.3.fill", variableValue: level)
                    .font(.system(size: 17, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white.opacity(0.12)))
            }
            .buttonStyle(PadStyle())
            .accessibilityLabel(volume.muted ? Text("取消靜音") : Text("靜音"))

            if volume.adjustable {
                Slider(value: Binding(get: { level }, set: { value in
                    dragged = (value, Date())
                    set(value)
                }), in: 0...1)
                .tint(Palette.leaving)
                .opacity(volume.muted ? 0.45 : 1)
                .accessibilityLabel("Mac 的音量")

                Text(level, format: .percent.precision(.fractionLength(0)))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(volume.muted ? .secondary : .primary)
                    .frame(minWidth: 44, alignment: .trailing)
            } else {
                Text("這個聲音輸出不能調音量")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(minHeight: 60)
        .background(Card(radius: 20))
    }
}

/// 雷射筆模式下的上一頁、下一頁。
private struct TurnButton: View {
    let title: LocalizedStringKey
    let symbol: String
    var prominent = false

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(prominent ? Color.black : Color.white)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background {
                if prominent {
                    RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.stageGradient)
                } else {
                    Card(radius: 18)
                }
            }
    }
}
