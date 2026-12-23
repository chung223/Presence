import PresenceLink
import SwiftUI
import UIKit

/// 把手機當 Mac 的觸控板與鍵盤。Mac 上要打開「允許用 iPhone 操作這台 Mac」。
///
/// 一律用深色，跟簡報畫面一致；手機可能放在桌上或沙發上用，畫面太亮很刺眼。
/// 打開鍵盤時觸控板還在，可以邊打字邊移動游標。
struct RemoteInputView: View {
    let model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage("trackpadSpeed") private var speed = 1.0
    /// 點一下馬上再按住滑動算拖曳。預設關：點完馬上移動游標會誤觸（2026-12-19 用戶回報）。
    @AppStorage("trackpadTapDrag") private var tapDrag = false
    @AppStorage("trackpadHaptics") private var haptics = HapticStrength.normal
    /// 點一下算點擊。關掉後只有下面的左右鍵才是點擊，手指碰到觸控板不會誤點。
    @AppStorage("trackpadTapClick") private var tapClick = true
    /// 已經送出「按下」、還沒送出「放開」的滑鼠鍵。
    @State private var buttonsDown: Set<MouseButton> = []
    /// 「放開」沒送到 Mac 的滑鼠鍵（那一瞬間連線不能用）：能送了馬上補，不然 Mac 上一直按著。
    @State private var owedReleases: Set<MouseButton> = []
    /// 用過一次就不再自動顯示手勢圖：畫面上只留觸控區，要看再從選單叫出來。
    @AppStorage("trackpadGuideSeen") private var guideSeen = false
    @State private var guideRequested = false
    @State private var typing = false
    /// 有鉸鏈的裝置（iPhone Duo）。其他 iPhone 維持一般的版面。
    @State private var foldable = false
    /// 半開：畫面被折線分成兩半。
    @State private var folded = false
    /// 半開時像書本一樣拿：折線是直的，兩半左右並排。系統的鍵盤也會分成左右兩塊，兩邊都只剩上面一段。
    @State private var sideBySide = false
    /// 內容區夠寬（iPhone Duo 全開）：左邊多放一塊常用動作，右邊是觸控板。
    @State private var wide = false
    /// 摺線在螢幕上的位置：兩欄的空隙要跨在摺線上。
    @State private var foldX: CGFloat?
    /// 按了還沒用掉的修飾鍵：按一下 ⌘ 再打 C 就是 ⌘C，用完自動放開。
    @State private var modifiers: InputModifiers = []
    /// 動了游標或點了別的地方：Mac 的游標不在原本的位置了，手機上打到一半的字重新算起。
    @State private var textReset = 0
    /// 斷線太久、剛才打的字沒送出：觸控區顯示一下提醒。
    @State private var droppedNotice = false
    @State private var droppedWarnings = 0
    @GestureState private var leftHeld = false
    @GestureState private var rightHeld = false

    var body: some View {
        let ready = model.remoteInputReady
        layout(ready: ready)
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, typing ? 6 : 12)
        .background(StageBackground())
        .background {
            if #available(iOS 27.1, *) { HingeReader { foldable = $0 } }
        }
        .background { FoldReader { foldX = $0 } }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 700 } action: { wide = $0 }
        .preferredColorScheme(.dark)
        // 深色畫面上的按鈕用白的，不跟著 App 的霧藍
        .tint(.white)
        .animation(Motion.quick, value: typing)
        .animation(Motion.quick, value: folded)
        .animation(Motion.state, value: wide)
        .animation(Motion.state, value: ready)
        .sensoryFeedback(.warning, trigger: droppedWarnings)
        .persistentSystemOverlays(.hidden)
        // 從邊緣開始滑動時先給觸控板，不要叫出主畫面或控制中心
        .defersSystemGestures(on: .all)
        .onChange(of: leftHeld) { _, down in send([.button(.left, down: down)]) }
        .onChange(of: rightHeld) { _, down in send([.button(.right, down: down)]) }
        .onChange(of: ready) { _, ready in if ready { sendOwedReleases() } }
        // 打開畫面時還沒連上、或中途斷線又連上：Mac 斷線時已經結束這次操作，要再開始一次
        .onChange(of: model.link.state) { _, state in
            guard state == .connected else { return }
            Task { await model.setRemoteInput(true) }
            // 只斷一下時 `ready` 一直是 true，不會走到上面那行
            sendOwedReleases()
        }
        // 斷線太久，打的字沒送到：文字框清掉，才不會跟 Mac 上的對不起來；震一下並說一聲，不要默默消失
        .onChange(of: model.link.droppedInput) {
            textReset += 1
            droppedWarnings += 1
            droppedNotice = true
        }
        .task(id: droppedWarnings) {
            guard droppedNotice else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { droppedNotice = false }
        }
        .onChange(of: scenePhase) { _, phase in
            // 切到背景時手機鎖住也不會有人繼續操作：先放開，回來再開始
            if phase == .active {
                Task { await model.setRemoteInput(true) }
            } else if phase == .background {
                Task { await model.setRemoteInput(false) }
            }
        }
        .onAppear {
            // 操作到一半手機自動鎖定很煩，關掉畫面就恢復
            UIApplication.shared.isIdleTimerDisabled = true
            // 主畫面的錯誤不要帶進來
            model.clearError()
            Task { await model.setRemoteInput(true) }
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "PresenceTrackpadDrive") { Task { await model.driveTrackpadForTest() } }
            // App Store 截圖：打開鍵盤的畫面
            if UserDefaults.standard.bool(forKey: "PresenceDemoTyping") { typing = true }
            #endif
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.clearError()
            Task { await model.setRemoteInput(false) }
        }
        #if DEBUG
        // 宣傳影片：這個畫面蓋在主畫面上，主畫面的字幕和結尾看不到
        .overlay(alignment: .top) { DemoCaption(text: model.demoCaption, top: true) }
        .overlay { if model.demoEndCard { DemoEndCard().environment(\.colorScheme, .light) } }
        .animation(.easeInOut(duration: 0.6), value: model.demoEndCard)
        #endif
    }

    // MARK: - 版面

    /// 一般 iPhone 與全開、合上時是同一個版面。iPhone Duo 半開時像迷你筆電，用疊放排列把兩半分在折線兩邊：
    /// 系統依拿的方向決定上下或左右，手放的那一半（主要內容）在下面或右邊。
    @ViewBuilder
    private func layout(ready: Bool) -> some View {
        #if DEBUG
        // 檢查半開的版面：模擬器要在 Device Hub 才能開合，這個參數在一般 iPhone 上把兩半分開畫
        if UserDefaults.standard.bool(forKey: "PresenceDemoFold") {
            GeometryReader { space in
                VStack(spacing: 0) {
                    viewHalf(ready: ready).frame(height: space.size.height / 2)
                    handHalf(ready: ready).frame(height: space.size.height / 2)
                }
            }
            .ignoresSafeArea(.keyboard)
        } else {
            realLayout(ready: ready)
        }
        #else
        realLayout(ready: ready)
        #endif
    }

    @ViewBuilder
    private func realLayout(ready: Bool) -> some View {
        if #available(iOS 27.1, *), foldable {
            ArrangementView {
                Group {
                    if folded {
                        handHalf(ready: ready)
                    } else if wide, !typing {
                        columns(ready: ready)
                    } else {
                        singleScreen(ready: ready)
                    }
                }
                .background { ArrangementReader { folded = !$0 } }
            } secondary: {
                if folded { viewHalf(ready: ready) } else { Color.clear.allowsHitTesting(false) }
            }
            .arrangementViewStyle(.overlay)
            .background {
                // 量整個螢幕，不算鍵盤：打開鍵盤後剩下的高度不代表拿的方向
                Color.clear
                    .ignoresSafeArea(.keyboard)
                    .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { sideBySide = $0 }
            }
        } else {
            singleScreen(ready: ready)
        }
    }

    private func singleScreen(ready: Bool) -> some View {
        VStack(spacing: 10) {
            header()
            trackpad(ready: ready)
            if typing {
                typingBar(ready: ready)
            } else {
                buttons(ready: ready)
            }
        }
    }

    /// iPhone Duo 全開：不是把觸控板放大，而是左邊多一塊常用動作（拷貝、切換 App、上一頁…），
    /// 這些事用觸控板加鍵盤要好幾步。觸控板在右邊，跟半開時手放的那一半同一邊。
    /// 打字時系統鍵盤占掉下半，回到一般的版面。兩欄的空隙對準摺線，可以按的東西不壓在摺線上。
    private func columns(ready: Bool) -> some View {
        GeometryReader { geo in
            let split = PresenterView.split(width: geo.size.width, minX: geo.frame(in: .global).minX, fold: foldX)
            HStack(spacing: split.gap) {
                VStack(spacing: 10) {
                    header()
                    QuickActions(modifiers: $modifiers, haptics: haptics) { events in send(events) }
                    KeyRow(modifiers: $modifiers) { events in send(events) }
                }
                .opacity(ready ? 1 : 0.45)
                .frame(width: split.left)
                VStack(spacing: 10) {
                    trackpad(ready: ready)
                    buttons(ready: ready)
                }
                .frame(width: split.right)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// 手放的那一半：平常是觸控板和左右鍵。打字時像筆電拿，整塊讓給系統鍵盤；像書本拿，鍵盤上面還有空間，觸控板留在這裡。
    @ViewBuilder
    private func handHalf(ready: Bool) -> some View {
        if typing {
            if sideBySide { trackpad(ready: ready) } else { Color.clear.allowsHitTesting(false) }
        } else {
            VStack(spacing: 10) {
                trackpad(ready: ready)
                buttons(ready: ready)
            }
        }
    }

    /// 看的那一半：平常顯示現在操作哪個 App。打字時文字框和按鍵列在這裡，貼著鍵盤；
    /// 像筆電拿時觸控板也在這裡，不必靠系統把它們推到鍵盤上面，打字時也能移動游標。
    private func viewHalf(ready: Bool) -> some View {
        VStack(spacing: 10) {
            header(showsApp: typing)
            if typing {
                if sideBySide { Spacer(minLength: 0) } else { trackpad(ready: ready) }
                typingBar(ready: ready)
            } else {
                MacGlance(app: model.link.status?.frontApp, macName: model.pairing?.macName ?? "Mac")
            }
        }
    }

    // MARK: - 上面一列

    /// `showsApp` 是 false 時 App 的名稱另外放大顯示，這裡不重複。
    private func header(showsApp: Bool = true) -> some View {
        HStack(spacing: 10) {
            Button("結束", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
                .font(.headline)
                .frame(width: 42, height: 42)
                .background(Card(radius: 21))
            VStack(alignment: .leading, spacing: 1) {
                Text(model.pairing?.macName ?? "Mac")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if showsApp, let app = model.link.status?.frontApp {
                    Label(app, systemImage: "macwindow")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            options
            Button(typing ? "收起鍵盤" : "打開鍵盤", systemImage: typing ? "keyboard.chevron.compact.down" : "keyboard") {
                typing.toggle()
            }
            .labelStyle(.iconOnly)
            .font(.headline)
            .foregroundStyle(typing ? .black : .white)
            .frame(width: 42, height: 42)
            .background {
                if typing { Circle().fill(Palette.stageGradient) } else { Card(radius: 21) }
            }
            // 不能操作時跟左右鍵一樣壓暗；已經打開的還是要收得起來
            .opacity(block == nil || typing ? 1 : 0.45)
            .disabled(block != nil && !typing)
        }
        .buttonStyle(PadStyle())
        .cappedTypeSize()
    }

    private var options: some View {
        Menu("選項", systemImage: "ellipsis") {
            Picker("速度", selection: $speed) {
                Label("慢", systemImage: "tortoise").tag(0.7)
                Label("一般", systemImage: "gauge.with.dots.needle.50percent").tag(1.0)
                Label("快", systemImage: "hare").tag(1.5)
            }
            .pickerStyle(.menu)
            Picker("震動", selection: $haptics) {
                Text("弱").tag(HapticStrength.weak)
                Text("一般").tag(HapticStrength.normal)
                Text("強").tag(HapticStrength.strong)
            }
            .pickerStyle(.menu)
            Toggle("點一下來點按", systemImage: "hand.point.up.left", isOn: $tapClick)
            Toggle("點兩下拖曳", systemImage: "hand.tap", isOn: $tapDrag)
                .disabled(!tapClick)
            Button("手勢", systemImage: "hand.draw") {
                typing = false
                guideRequested = true
            }
        }
        .labelStyle(.iconOnly)
        .font(.headline)
        .foregroundStyle(.white)
        .frame(width: 42, height: 42)
        .background(Card(radius: 21))
    }

    /// 現在不能操作的原因；nil 表示可以。畫在觸控區中間，版面不會因此跳動。
    private var block: PadBlock? {
        let state = model.link.state
        // 斷一下正在連回來：不顯示，藍牙偶爾斷一兩秒，畫面跟著閃很煩
        if !model.link.usable, !model.link.inputOnHold {
            switch state {
            // 知道原因、或找了一陣子還找不到，就說那件事，跟主畫面同一句（Mac 解除配對後不會自己連上，不能一直寫連線中）。
            // 正在找或正在連，還不算連不上；idle 是兩次重連之間的一瞬間，也歸到連線中，提示才不會來回跳
            case .idle, .searching, .connecting: return model.connectionHint.map(PadBlock.hint) ?? .connecting
            // 講出是藍牙的問題（藍牙沒有開啟、沒有藍牙權限）
            case .bluetoothOff, .unauthorized: return model.connectionHint.map(PadBlock.hint) ?? .offline
            case .notPaired, .connected: return .offline
            }
        }
        // 連上了但狀態還沒到：還在連線，不是 Mac 太舊
        guard let status = model.link.status else { return .connecting }
        switch status.remoteInputSupport {
        case nil: return .outdated
        case .disabled: return .notAllowed
        case .noAccessibility: return .noAccessibility
        case .enabled: return status.locked ? .locked : nil
        }
    }

    // MARK: - 觸控板

    private func trackpad(ready: Bool) -> some View {
        ZStack {
            Card(radius: 26)
            // 字丟掉多半是斷線太久：先說字沒送出（約 3 秒），再顯示連不上的原因
            if droppedNotice {
                DroppedTextNotice().transition(.appear)
            } else if let block {
                PadBlockView(block: block).transition(.appear)
            } else if !typing, !guideSeen || guideRequested {
                // 打字時要的是一塊空白的觸控區，手勢圖只會跟文字框搶注意力
                GestureGuide(compact: verticalSizeClass == .compact, tapClick: tapClick, tapDrag: tapDrag && tapClick)
                    .cappedTypeSize()
                    .transition(.appear)
            }
            TrackpadSurface(trackingSpeed: speed, tapToClick: tapClick, tapToDrag: tapDrag, haptics: haptics) { events in
                // 手指每動一下都會進來：沒有變才寫，不然每一筆都寫一次設定、重畫一次畫面
                if !guideSeen { guideSeen = true }
                if guideRequested { guideRequested = false }
                // 按住下面的鍵時又點到觸控板：這一下會讓 Mac 把按著的鍵放開，拖曳就斷了，不送
                send(events.filter { event in
                    switch event {
                    case .click(.left): !leftHeld
                    case .click(.right): !rightHeld
                    default: true
                    }
                })
            }
            .clipShape(.rect(cornerRadius: 26, style: .continuous))
            .accessibilityElement()
            .accessibilityLabel("觸控板")
            // 開著旁白時手指的移動平常會被旁白收走：點兩下之後就直接交給觸控板
            .accessibilityDirectTouch(true, options: .requiresActivation)
        }
        .allowsHitTesting(ready)
        .animation(Motion.quick, value: guideSeen)
        .animation(Motion.quick, value: guideRequested)
        .animation(Motion.quick, value: block)
        .animation(Motion.state, value: droppedNotice)
    }

    /// 像筆電的實體按鍵，一條分成左右兩半：按住左鍵，再用手指滑觸控板就是拖曳。
    private func buttons(ready: Bool) -> some View {
        HStack(spacing: 1) {
            mouseButton("左鍵", held: leftHeld, state: $leftHeld)
            mouseButton("右鍵", held: rightHeld, state: $rightHeld)
        }
        .frame(height: 56)
        .clipShape(.rect(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.09), lineWidth: 1)
        }
        .opacity(ready ? 1 : 0.45)
        .allowsHitTesting(ready)
        .cappedTypeSize()
    }

    private func mouseButton(_ title: LocalizedStringKey, held: Bool, state: GestureState<Bool>) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(held ? AnyShapeStyle(Palette.clay.opacity(0.55)) : AnyShapeStyle(Color.white.opacity(0.07)))
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).updating(state) { _, value, _ in value = true })
            .sensoryFeedback(.impact(flexibility: .solid, intensity: haptics.buttonIntensity), trigger: held)
            .accessibilityAddTraits(.isButton)
    }

    // MARK: - 鍵盤

    private func typingBar(ready: Bool) -> some View {
        VStack(spacing: 8) {
            RemoteTextBox(active: typing, reset: textReset, modifiers: $modifiers) { events in
                send(events, keepsText: true)
            }
            .frame(height: 40)
            .background(Card(radius: 14))
            KeyRow(modifiers: $modifiers) { events in send(events) }
        }
        .opacity(ready ? 1 : 0.45)
        .allowsHitTesting(ready)
    }

    /// 回傳 false 表示送不到 Mac。
    @discardableResult
    private func send(_ events: [InputEvent], keepsText: Bool = false) -> Bool {
        guard model.remoteInputReady, model.sendInput(events) else {
            for case .button(let button, down: false) in events where buttonsDown.contains(button) {
                owedReleases.insert(button)
            }
            return false
        }
        for case .button(let button, let down) in events {
            if down { buttonsDown.insert(button) } else { buttonsDown.remove(button) }
            owedReleases.remove(button)
        }
        if !keepsText, events.contains(where: Self.movesTheCaret) { textReset += 1 }
        return true
    }

    /// 連線恢復了：補送沒送到的「放開」。Mac 斷線時自己會放開，多送一次沒有影響。
    private func sendOwedReleases() {
        let owed = owedReleases
        owedReleases = []
        guard !owed.isEmpty else { return }
        send(owed.map { .button($0, down: false) })
    }

    private static func movesTheCaret(_ event: InputEvent) -> Bool {
        switch event {
        case .click, .button, .key, .shortcut, .gesture: true
        case .move, .scroll, .scrollEnded, .stopScrolling, .text: false
        }
    }
}

/// 半開時看的那一半：抬頭就知道按鍵會送到哪個 App。
private struct MacGlance: View {
    let app: String?
    let macName: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "macwindow")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Palette.leaving)
                .accessibilityHidden(true)
            Text(app ?? macName)
                .font(.system(.title, design: .rounded).weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@available(iOS 27.1, *)
struct HingeReader: View {
    let changed: (Bool) -> Void

    var body: some View {
        Color.clear.onHingeChange { _, context in
            #if DEBUG
            LinkLog.write("鉸鏈：\(context.hinge.map { "\($0.status) \($0.angle.degrees)°" } ?? "沒有")")
            #endif
            changed(context.hinge != nil)
        }
    }
}

/// 斷線太久、打的字丟掉時，觸控區中間顯示幾秒。
private struct DroppedTextNotice: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.bubble.fill")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Palette.warn)
                .accessibilityHidden(true)
            Text("剛才打的字沒送出")
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// 現在不能操作的原因：一個圖示、一行字，不寫成句子。
private enum PadBlock: Equatable {
    case connecting, offline, outdated, notAllowed, noAccessibility, locked
    /// 連不上的原因：圖示與文案都用主畫面那一套（藍牙沒有開啟、Mac 已經解除配對、找不到 Mac…）。
    case hint(ConnectionHint)

    var symbol: String {
        switch self {
        case .connecting: "antenna.radiowaves.left.and.right"
        case .offline: "antenna.radiowaves.left.and.right.slash"
        case .hint(let hint): hint.symbol
        case .outdated: "arrow.down.circle"
        case .notAllowed: "switch.2"
        case .noAccessibility: "accessibility"
        case .locked: "lock.fill"
        }
    }

    /// 等一下就好的用灰色，Mac 鎖著是平常的事，其他的要使用者動手。
    var tint: Color {
        switch self {
        case .connecting: .secondary
        case .locked: Palette.leaving
        case .hint(let hint): hint.tint
        case .offline, .outdated, .notAllowed, .noAccessibility: Palette.warn
        }
    }

    var title: String {
        switch self {
        case .connecting: String(localized: "正在連線到 Mac…")
        case .offline: String(localized: "連不上 Mac")
        case .hint(let hint): hint.title
        case .outdated: String(localized: "請更新 Mac 上的 Presence")
        case .notAllowed: String(localized: "在 Mac 上打開")
        case .noAccessibility: String(localized: "Mac 需要輔助使用權限")
        case .locked: String(localized: "Mac 已鎖定")
        }
    }
}

private struct PadBlockView: View {
    let block: PadBlock

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: block.symbol)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(block.tint)
                .accessibilityHidden(true)
            WordText(block.title)
                .font(.headline)
                .multilineTextAlignment(.center)
            if block == .notAllowed {
                // 設定在哪裡：跟 Mac 上的名稱一字不差，照著點就到
                // 放不下（法文、德文）就上下排，不縮字
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { path(arrow: "chevron.forward") }
                    VStack(spacing: 6) { path(arrow: "chevron.down") }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(20)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func path(arrow: String) -> some View {
        Text("iPhone 遙控").lineLimit(1)
        Image(systemName: arrow).font(.caption.weight(.bold)).foregroundStyle(Palette.leaving)
        Text("允許 iPhone 操作").lineLimit(1)
    }
}

/// 觸控板、按鍵與簡報遙控的震動強度（設定頁或觸控板的選單裡選）。
enum HapticStrength: Int {
    case weak, normal, strong

    /// 左右鍵與常用動作那種「按下去」的震動。
    var buttonIntensity: Double {
        switch self {
        case .weak: 0.35
        case .normal: 0.6
        case .strong: 1
        }
    }

    /// 簡報翻頁：要不看螢幕也感覺得到，本來就比一般按鍵重。
    var pageTurnIntensity: Double {
        switch self {
        case .weak: 0.45
        case .normal: 0.8
        case .strong: 1
        }
    }

    /// 觸控板上點一下（輕）與右鍵、三指滑動（重）：強的時候換成更重的馬達樣式，光調強度不夠明顯。
    var tapStyles: (light: UIImpactFeedbackGenerator.FeedbackStyle, firm: UIImpactFeedbackGenerator.FeedbackStyle, intensity: CGFloat) {
        switch self {
        case .weak: (.light, .medium, 0.5)
        case .normal: (.light, .medium, 1)
        case .strong: (.medium, .heavy, 1)
        }
    }
}

private enum TrackpadGesture: CaseIterable, Identifiable {
    case move, click, rightClick, scroll, drag, swipe

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .move: "移動"
        case .click: "左鍵"
        case .rightClick: "右鍵"
        case .scroll: "捲動"
        case .drag: "拖曳"
        case .swipe: "切換"
        }
    }

    /// 畫面上用圖表達幾隻手指，VoiceOver 要講出來。
    func spoken(tapClick: Bool, tapDrag: Bool) -> LocalizedStringKey {
        switch self {
        case .move: "一指滑動，移動游標"
        case .click: tapClick ? "一指點一下，左鍵" : "按下面的左鍵"
        case .rightClick: tapClick ? "兩指點一下，右鍵" : "按下面的右鍵"
        case .scroll: "兩指滑動，捲動"
        case .drag: tapDrag ? "點一下再按住滑動，拖曳" : "按住左鍵再滑動，拖曳"
        case .swipe: "三指滑動，切換桌面與 Mission Control"
        }
    }
}

/// 手勢圖：第一次打開時放在觸控區上，碰一下就收起來。
/// 一次只示範一個手勢，六個一起動太吵；開了「減少動態效果」就全部靜止。
private struct GestureGuide: View {
    let compact: Bool
    /// 「點一下來點按」有沒有開：沒開時左鍵、右鍵那兩格畫的是按下面的鍵。
    let tapClick: Bool
    /// 「點兩下拖曳」有沒有開：沒開時拖曳那一格畫的是按住左鍵再滑。
    let tapDrag: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 每個手勢示範幾秒。
    private static let slot = 1.8

    var body: some View {
        Group {
            if reduceMotion {
                grid(time: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                    grid(time: timeline.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func grid(time: TimeInterval?) -> some View {
        let gestures = TrackpadGesture.allCases
        let active = time.map { Int($0 / Self.slot) % gestures.count }
        let progress = time.map { ($0 / Self.slot).truncatingRemainder(dividingBy: 1) }
        return Grid(horizontalSpacing: compact ? 18 : 16, verticalSpacing: compact ? 12 : 26) {
            ForEach(0..<2, id: \.self) { row in
                GridRow {
                    ForEach(0..<3, id: \.self) { column in
                        let index = row * 3 + column
                        tile(gestures[index], progress: active == index ? progress : nil)
                    }
                }
            }
        }
    }

    private func tile(_ gesture: TrackpadGesture, progress: Double?) -> some View {
        VStack(spacing: compact ? 5 : 10) {
            GestureGlyph(gesture: gesture, progress: progress, tapClick: tapClick, tapDrag: tapDrag)
                .frame(width: compact ? 58 : 100, height: compact ? 58 : 100)
                .background {
                    RoundedRectangle(cornerRadius: compact ? 13 : 22, style: .continuous)
                        .strokeBorder(.white.opacity(progress == nil ? 0.12 : 0.25), lineWidth: 1)
                }
            Text(gesture.title)
                .font(compact ? .caption : .subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(progress == nil ? 0.65 : 1))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(gesture.spoken(tapClick: tapClick, tapDrag: tapDrag))
    }
}

/// 一格手勢圖：小觸控板上幾隻手指怎麼動。`progress` 是 0～1 的動畫進度，nil 是靜止的樣子。
private struct GestureGlyph: View {
    let gesture: TrackpadGesture
    let progress: Double?
    var tapClick = true
    var tapDrag = true

    var body: some View {
        Canvas { context, size in
            let t = progress ?? 0.68
            let color: Color = progress == nil ? .white.opacity(0.55) : Palette.leaving
            let radius = size.width * 0.095

            func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * size.width, y: y * size.height) }
            func finger(_ point: CGPoint) {
                let box = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: box), with: .color(color))
            }
            func trail(_ from: CGPoint, _ to: CGPoint) {
                var path = Path()
                path.move(to: from)
                path.addLine(to: to)
                context.stroke(path, with: .color(color.opacity(0.35)), style: StrokeStyle(lineWidth: radius * 0.9, lineCap: .round))
            }
            func ripple(_ point: CGPoint, _ amount: Double) {
                guard amount > 0, amount < 1 else { return }
                let r = radius * (1.2 + amount * 1.5)
                let box = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
                context.stroke(Path(ellipseIn: box), with: .color(color.opacity(1 - amount)), lineWidth: 1.5)
            }
            /// 前後留一點停頓，看得出開始和結束。
            func eased(_ from: Double, _ to: Double) -> Double {
                let x = min(max((t - from) / (to - from), 0), 1)
                return x * x * (3 - 2 * x)
            }
            func between(_ a: Double, _ b: Double, _ amount: Double) -> Double { a + (b - a) * amount }
            /// 下面那條左右鍵，按其中一半。
            func pressKey(right: Bool) {
                let bar = CGRect(x: 0.12 * size.width, y: 0.62 * size.height, width: 0.76 * size.width, height: 0.2 * size.height)
                context.stroke(Path(roundedRect: bar, cornerRadius: bar.height * 0.35), with: .color(color.opacity(0.6)), lineWidth: 1.5)
                let center = at(right ? 0.69 : 0.31, 0.72)
                ripple(center, progress == nil ? 0.35 : (t - 0.2) / 0.55)
                finger(center)
            }

            switch gesture {
            case .move:
                let m = eased(0.12, 0.82)
                let start = at(0.28, 0.72)
                let end = at(between(0.28, 0.72, m), between(0.72, 0.28, m))
                trail(start, end)
                finger(end)
            case .click where !tapClick:
                pressKey(right: false)
            case .rightClick where !tapClick:
                pressKey(right: true)
            case .click:
                let center = at(0.5, 0.5)
                ripple(center, progress == nil ? 0.35 : (t - 0.2) / 0.55)
                finger(center)
            case .rightClick:
                for point in [at(0.3, 0.5), at(0.7, 0.5)] {
                    ripple(point, progress == nil ? 0.35 : (t - 0.2) / 0.55)
                    finger(point)
                }
            case .scroll:
                let m = eased(0.12, 0.82)
                for x in [0.39, 0.61] {
                    let end = at(x, between(0.72, 0.28, m))
                    trail(at(x, 0.72), end)
                    finger(end)
                }
            case .drag:
                // 手指帶著一個方塊走。開了「點兩下拖曳」：先點一下，再按住滑動；沒開：另一隻手指按住下面的左鍵
                let m = eased(0.35, 0.88)
                let x = between(0.3, 0.7, m)
                let y = tapDrag ? 0.5 : 0.4
                let side = size.width * 0.3
                let block = CGRect(x: x * size.width - side / 2, y: y * size.height - side / 2, width: side, height: side)
                context.stroke(Path(roundedRect: block, cornerRadius: side * 0.22), with: .color(color.opacity(0.6)), lineWidth: 1.5)
                if tapDrag {
                    ripple(at(0.3, y), progress == nil ? -1 : t / 0.32)
                } else {
                    let key = CGRect(x: 0.12 * size.width, y: 0.76 * size.height, width: 0.36 * size.width, height: 0.14 * size.height)
                    context.fill(Path(roundedRect: key, cornerRadius: key.height * 0.4), with: .color(color.opacity(0.35)))
                    finger(at(0.3, 0.83))
                }
                finger(at(x, y))
            case .swipe:
                let m = eased(0.12, 0.82)
                for (y, x) in zip([0.3, 0.5, 0.7], [0.0, 0.05, 0.0]) {
                    let start = at(0.26 + x, y)
                    let end = at(between(0.26, 0.7, m) + x, y)
                    trail(start, end)
                    finger(end)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// 全開時左邊那一塊：一按就做完的常用動作。
private enum QuickAction: CaseIterable, Identifiable {
    case copy, paste, undo
    case selectAll, switchApp, missionControl
    case closeWindow, search, fullScreen
    case back, forward, playPause

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .copy: "拷貝"
        case .paste: "貼上"
        case .undo: "還原"
        case .selectAll: "全選"
        case .switchApp: "切換 App"
        case .missionControl: "所有視窗"
        case .closeWindow: "關閉視窗"
        case .search: "搜尋"
        case .fullScreen: "全螢幕"
        case .back: "返回"
        case .forward: "往前"
        case .playPause: "播放／暫停"
        }
    }

    var symbol: String {
        switch self {
        case .copy: "doc.on.doc"
        case .paste: "doc.on.clipboard"
        case .undo: "arrow.uturn.backward"
        case .selectAll: "character.textbox"
        case .switchApp: "rectangle.2.swap"
        case .missionControl: "rectangle.3.group"
        case .closeWindow: "xmark.rectangle"
        case .search: "magnifyingglass"
        case .fullScreen: "arrow.up.left.and.arrow.down.right"
        case .back: "chevron.backward"
        case .forward: "chevron.forward"
        case .playPause: "playpause"
        }
    }

    /// 寫在按鈕上的按鍵：看久了就記得，回到實體鍵盤也用得上。
    var keys: String {
        switch self {
        case .copy: "⌘C"
        case .paste: "⌘V"
        case .undo: "⌘Z"
        case .selectAll: "⌘A"
        case .switchApp: "⌘⇥"
        case .missionControl: "⌃↑"
        case .closeWindow: "⌘W"
        case .search: "⌘space"
        case .fullScreen: "⌃⌘F"
        case .back: "⌘["
        case .forward: "⌘]"
        case .playPause: "space"
        }
    }

    /// 先按了下面那排的修飾鍵就一起算：⇧ 加「還原」是重做。
    func event(adding extra: InputModifiers) -> InputEvent {
        switch self {
        case .copy: .shortcut("c", extra.union(.command))
        case .paste: .shortcut("v", extra.union(.command))
        case .undo: .shortcut("z", extra.union(.command))
        case .selectAll: .shortcut("a", extra.union(.command))
        case .switchApp: .key(.tab, extra.union(.command))
        case .missionControl: .gesture(.missionControl)
        case .closeWindow: .shortcut("w", extra.union(.command))
        case .search: .key(.space, extra.union(.command))
        case .fullScreen: .shortcut("f", extra.union([.control, .command]))
        case .back: .shortcut("[", extra.union(.command))
        case .forward: .shortcut("]", extra.union(.command))
        case .playPause: .key(.space, extra)
        }
    }
}

private struct QuickActions: View {
    @Binding var modifiers: InputModifiers
    let haptics: HapticStrength
    let send: ([InputEvent]) -> Void
    @State private var presses = 0

    private static let rows: [[QuickAction]] = stride(from: 0, to: QuickAction.allCases.count, by: 3).map {
        Array(QuickAction.allCases[$0..<min($0 + 3, QuickAction.allCases.count)])
    }

    var body: some View {
        // 撐滿左欄：每顆一樣大，四列三欄
        VStack(spacing: 8) {
            ForEach(Self.rows, id: \.first) { row in
                HStack(spacing: 8) {
                    ForEach(row) { action in tile(action) }
                }
            }
        }
        .buttonStyle(PadStyle())
        .cappedTypeSize()
        .sensoryFeedback(.impact(flexibility: .solid, intensity: haptics.buttonIntensity), trigger: presses)
    }

    private func tile(_ action: QuickAction) -> some View {
        Button {
            send([action.event(adding: modifiers)])
            modifiers = []
            presses += 1
        } label: {
            VStack(spacing: 6) {
                Image(systemName: action.symbol)
                    .font(.title2)
                    .frame(height: 30)
                Text(action.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .multilineTextAlignment(.center)
                Text(action.keys)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Card(radius: 18))
            .contentShape(.rect)
        }
    }
}

/// Esc、Tab、修飾鍵與方向鍵：手機鍵盤上沒有的鍵。
private struct KeyRow: View {
    @Binding var modifiers: InputModifiers
    let send: ([InputEvent]) -> Void

    var body: some View {
        // 三組：功能鍵、修飾鍵、方向鍵。每顆一樣寬，組之間只留空隙：分組各占三分之一的話，修飾鍵會被擠得最窄
        HStack(spacing: 3) {
            key(.escape, title: "esc", label: "Esc")
            key(.tab, title: "tab", label: "Tab")
            groupGap
            modifier(.control, title: "⌃", label: "Control")
            modifier(.option, title: "⌥", label: "Option")
            modifier(.shift, title: "⇧", label: "Shift")
            modifier(.command, title: "⌘", label: "Command")
            groupGap
            key(.left, title: "←", label: "左")
            key(.up, title: "↑", label: "上")
            key(.down, title: "↓", label: "下")
            key(.right, title: "→", label: "右")
        }
        .font(.callout.weight(.medium))
        .buttonStyle(PadStyle())
        .cappedTypeSize()
    }

    private var groupGap: some View {
        Color.clear.frame(width: 5, height: 1).accessibilityHidden(true)
    }

    private func key(_ key: InputKey, title: String, label: LocalizedStringKey) -> some View {
        Button {
            send([.key(key, modifiers)])
            modifiers = []
        } label: {
            keyLabel(title, on: false)
        }
        .accessibilityLabel(label)
    }

    private func modifier(_ modifier: InputModifiers, title: String, label: LocalizedStringKey) -> some View {
        let on = modifiers.contains(modifier)
        return Button {
            if on { modifiers.remove(modifier) } else { modifiers.insert(modifier) }
        } label: {
            keyLabel(title, on: on)
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
        .sensoryFeedback(.selection, trigger: on)
    }

    private func keyLabel(_ title: String, on: Bool) -> some View {
        Text(title)
            .minimumScaleFactor(0.7)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .foregroundStyle(on ? .black : .white)
            .background {
                if on {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.stageGradient)
                } else {
                    Card(radius: 10)
                }
            }
    }
}

// MARK: - 觸控區（UIKit）

/// SwiftUI 的手勢拿不到每隻手指的位置，這裡用 UIView 自己讀，交給 `TrackpadGestures` 判斷。
private struct TrackpadSurface: UIViewRepresentable {
    var trackingSpeed: Double
    var tapToClick: Bool
    var tapToDrag: Bool
    var haptics: HapticStrength
    let onEvents: ([InputEvent]) -> Void

    func makeUIView(context: Context) -> TrackpadTouchView {
        TrackpadTouchView()
    }

    func updateUIView(_ view: TrackpadTouchView, context: Context) {
        view.gestures.trackingSpeed = trackingSpeed
        view.gestures.tapToClick = tapToClick
        view.gestures.tapToDrag = tapToDrag
        view.haptics = haptics
        view.onEvents = onEvents
    }

    static func dismantleUIView(_ view: TrackpadTouchView, coordinator: ()) {
        view.cancelTouches()
    }
}

private final class TrackpadTouchView: UIView {
    var gestures = TrackpadGestures()
    var onEvents: ([InputEvent]) -> Void = { _ in }

    private var active: [UITouch] = []
    private var ids: [ObjectIdentifier: Int] = [:]
    private var nextID = 0
    private var dots: [ObjectIdentifier: CALayer] = [:]
    var haptics = HapticStrength.normal {
        didSet {
            guard haptics != oldValue else { return }
            let styles = haptics.tapStyles
            lightTap = UIImpactFeedbackGenerator(style: styles.light)
            firmTap = UIImpactFeedbackGenerator(style: styles.firm)
        }
    }
    private var lightTap = UIImpactFeedbackGenerator(style: .light)
    private var firmTap = UIImpactFeedbackGenerator(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("只從程式建立") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            active.append(touch)
            ids[ObjectIdentifier(touch)] = nextID
            nextID += 1
            addDot(for: touch)
        }
        lightTap.prepare()
        report(at: event?.timestamp)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        report(at: event?.timestamp)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        remove(touches)
        report(at: event?.timestamp)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        remove(touches)
        if active.isEmpty { cancelTouches() }
    }

    func cancelTouches() {
        remove(Set(active))
        deliver(gestures.cancel())
    }

    private func remove(_ touches: Set<UITouch>) {
        active.removeAll { touches.contains($0) }
        for touch in touches {
            let key = ObjectIdentifier(touch)
            ids[key] = nil
            dots.removeValue(forKey: key)?.removeFromSuperlayer()
        }
    }

    private func report(at time: TimeInterval?) {
        let touches = active.compactMap { touch -> TrackpadTouch? in
            guard let id = ids[ObjectIdentifier(touch)] else { return nil }
            let point = touch.location(in: self)
            return TrackpadTouch(id: id, x: point.x, y: point.y)
        }
        moveDots()
        deliver(gestures.update(touches, at: time ?? ProcessInfo.processInfo.systemUptime))
    }

    private func deliver(_ events: [InputEvent]) {
        guard !events.isEmpty else { return }
        for event in events {
            switch event {
            case .click(.left), .button(_, down: true): lightTap.impactOccurred(intensity: haptics.tapStyles.intensity)
            case .click, .gesture: firmTap.impactOccurred(intensity: haptics.tapStyles.intensity)
            default: break
            }
        }
        onEvents(events)
    }

    // MARK: 手指下面的光點

    private func addDot(for touch: UITouch) {
        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 56, height: 56)
        dot.cornerRadius = 28
        dot.backgroundColor = UIColor(Palette.clay).resolvedColor(with: traitCollection).withAlphaComponent(0.35).cgColor
        dot.position = touch.location(in: self)
        layer.addSublayer(dot)
        dots[ObjectIdentifier(touch)] = dot
    }

    private func moveDots() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for touch in active { dots[ObjectIdentifier(touch)]?.position = touch.location(in: self) }
        CATransaction.commit()
    }
}

// MARK: - 文字框（UIKit）

/// 打字用手機自己的鍵盤和輸入法：注音、拼音、聽寫都在手機上做完，組好的字才送給 Mac。
///
/// 手機上的文字變了就算出差別（`TextChange`）送過去，Mac 上馬上看得到。按 Return 送出 Return 並清空，
/// 文字框是空的時候按刪除，一樣送 Delete 給 Mac。
private struct RemoteTextBox: UIViewRepresentable {
    let active: Bool
    let reset: Int
    @Binding var modifiers: InputModifiers
    /// 回傳 false 表示送不到 Mac。
    let send: ([InputEvent]) -> Bool

    func makeUIView(context: Context) -> KeystrokeTextView {
        KeystrokeTextView()
    }

    func updateUIView(_ view: KeystrokeTextView, context: Context) {
        view.send = send
        view.modifiers = { modifiers }
        view.clearModifiers = { modifiers = [] }
        if context.coordinator.reset != reset {
            context.coordinator.reset = reset
            view.clear()
        }
        // 按了修飾鍵要打的是快捷鍵，換成英文鍵盤：注音、假名、韓文的按鍵會進組字或打出別的字，
        // ⌘ 加注音的「ㄇ」不會變成 ⌘A（2026-11-07 實測，組字根本不經過 `shouldChangeTextIn`）
        let keyboard: UIKeyboardType = modifiers.isEmpty ? .default : .asciiCapable
        if view.keyboardType != keyboard {
            view.keyboardType = keyboard
            view.reloadInputViews()
        }
        if active, !view.isFirstResponder {
            // 第一次顯示時還沒放進畫面，等下一輪才叫得出鍵盤
            Task { @MainActor in view.becomeFirstResponder() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(reset: reset) }

    final class Coordinator {
        var reset: Int

        init(reset: Int) {
            self.reset = reset
        }
    }
}

private final class KeystrokeTextView: UITextView, UITextViewDelegate {
    var send: ([InputEvent]) -> Bool = { _ in false }
    var modifiers: () -> InputModifiers = { [] }
    var clearModifiers: () -> Void = {}

    /// 已經送給 Mac 的文字。
    private var sent = ""
    private let placeholder = UILabel()

    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        backgroundColor = .clear
        textColor = .white
        tintColor = UIColor(Palette.leaving)
        // 這一格的高度是固定的，字再大就會被切掉
        font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: 18)
        textContainerInset = UIEdgeInsets(top: 9, left: 8, bottom: 9, right: 8)
        keyboardAppearance = .dark
        // 打什麼就送什麼：指令、網址、密碼不該被自動修改
        autocorrectionType = .no
        autocapitalizationType = .none
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        spellCheckingType = .no
        let hint = String(localized: "打字到 Mac")
        accessibilityLabel = hint
        placeholder.text = hint
        placeholder.font = font
        placeholder.textColor = .tertiaryLabel
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(equalTo: frameLayoutGuide.leadingAnchor, constant: 13),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: frameLayoutGuide.trailingAnchor, constant: -8),
            placeholder.centerYAnchor.constraint(equalTo: frameLayoutGuide.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("只從程式建立") }

    /// Mac 的游標換地方了：之後打的字從頭算起，不會回頭刪掉別的地方的字。
    func clear() {
        guard markedTextRange == nil else { return }
        text = ""
        sent = ""
        placeholder.isHidden = false
    }

    override func deleteBackward() {
        if text.isEmpty {
            _ = send([.key(.delete, modifiers())])
            clearModifiers()
        } else {
            super.deleteBackward()
        }
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
        // 組字中的 Return 是確定選字，不是換行
        guard markedTextRange == nil else { return true }
        if replacement == "\n" {
            if send([.key(.returnKey, modifiers())]) { clear() }
            clearModifiers()
            return false
        }
        // 按了 ⌘ 之類的修飾鍵再打字：這是快捷鍵，不是文字
        let held = modifiers()
        if !held.isEmpty, replacement.count == 1 {
            _ = send([.shortcut(replacement, held)])
            clearModifiers()
            return false
        }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        placeholder.isHidden = !text.isEmpty
        // 還在組字（注音選字前）就先不送，組好才送
        guard markedTextRange == nil else { return }
        let change = TextChange(from: sent, to: text)
        guard send(change.events) else {
            // 送不到 Mac（斷線太久）：改回已經送出的樣子，手機上看到的字才跟 Mac 上的一樣
            text = sent
            placeholder.isHidden = !text.isEmpty
            return
        }
        sent = text
    }
}
