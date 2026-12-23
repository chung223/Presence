import AppKit
import PresenceCore
import PresenceLink
import SwiftUI

/// 回來解鎖後，桌面上方中間出現幾秒的一小句：「離開 23 分鐘」。
/// 要不要出現、寫什麼由 `AppModel` 決定（分享螢幕、簡報、通話中都不會呼叫）；這裡只負責畫，
/// 點得穿、不搶焦點，有全螢幕的 App 時不出現。
final class WelcomeBackPanel {
    static let shared = WelcomeBackPanel()

    private static let linger: Duration = .seconds(4)
    /// 淡出的時間，結束後才把視窗收掉。
    private static let fadeOut: Duration = .milliseconds(400)
    /// 四周留給陰影和進場時的位移。
    fileprivate static let margin: CGFloat = 16
    private static let gapBelowMenuBar: CGFloat = 12

    private var panel: NSPanel?
    private var task: Task<Void, Never>?

    func show(_ message: WelcomeBack) {
        guard let screen = NSScreen.screens.first, !Self.isFullScreen(screen) else { return }
        close()
        let state = PillState()
        let view = NSHostingView(rootView: WelcomeBackPill(message: message, state: state))
        let size = view.fittingSize
        let panel = Self.makePanel()
        panel.contentView = view
        panel.setFrame(NSRect(x: screen.frame.midX - size.width / 2,
                              y: screen.visibleFrame.maxY - Self.gapBelowMenuBar + Self.margin - size.height,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
        self.panel = panel
        task = Task { [weak self] in
            state.isShown = true
            try? await Task.sleep(for: Self.linger)
            state.isShown = false
            try? await Task.sleep(for: Self.fadeOut)
            if !Task.isCancelled { self?.close() }
        }
    }

    private func close() {
        task?.cancel()
        task = nil
        panel?.close()
        panel = nil
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        // 就算沒偵測到正在分享螢幕，別人也看不到這一句
        panel.sharingType = .none
        return panel
    }

    /// 選單列不見了，而且有視窗蓋滿整個螢幕：全螢幕的 App，或正在播放的影片、簡報。只看大小，不需要螢幕錄製權限。
    private static func isFullScreen(_ screen: NSScreen) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        func level(_ window: [String: Any]) -> Int { window[kCGWindowLayer as String] as? Int ?? 0 }
        /// 左上角是 (0, 0) 的座標，跟主螢幕同一個原點；別台螢幕的視窗不會從這裡開始。
        func frame(_ window: [String: Any]) -> CGRect? {
            (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        }
        let menuBar = Int(CGWindowLevelForKey(.mainMenuWindow))
        // 每台螢幕各有一條選單列，要看的是這一台的
        if list.contains(where: {
            level($0) == menuBar && $0[kCGWindowOwnerName as String] as? String == "Window Server" && frame($0)?.origin == .zero
        }) { return false }
        // Dock 一直有一個蓋滿螢幕的透明視窗：不排除的話，平常就把選單列藏起來的人永遠看不到這一句
        let dock = Int(CGWindowLevelForKey(.dockWindow))
        // 有瀏海的螢幕，全螢幕的視窗不包含瀏海那一條
        let notch = screen.safeAreaInsets.top
        return list.contains { window in
            guard level(window) >= 0, level(window) != dock, let frame = frame(window) else { return false }
            return frame.minX == 0 && (0...notch).contains(frame.minY)
                && frame.width >= screen.frame.width && frame.height >= screen.frame.height - notch
        }
    }
}

@Observable
private final class PillState {
    var isShown = false
}

private struct WelcomeBackPill: View {
    let message: WelcomeBack
    let state: PillState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        WelcomeBackLabel(message: message)
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .padding(WelcomeBackPanel.margin)
            .opacity(state.isShown ? 1 : 0)
            .offset(y: state.isShown || reduceMotion ? 0 : -6)
            .animation(Motion.state, value: state.isShown)
    }
}

struct WelcomeBackLabel: View {
    let message: WelcomeBack

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: message.symbol).foregroundStyle(tint)
            Text(message.text).foregroundStyle(.primary)
        }
        .font(.system(size: 14, weight: .medium))
        .padding(.horizontal, 16)
        .frame(height: 40)
        // 不用半透明的材質：桌布花的時候字會看不清楚
        .background(Color(nsColor: .windowBackgroundColor), in: .capsule)
        .overlay { Capsule().strokeBorder(.separator, lineWidth: 1) }
        .fixedSize()
    }

    private var tint: Color {
        switch message {
        case .away: Palette.near
        case .someoneUnlocked, .phoneNotConnected: Palette.warn
        case .lowBattery: Palette.error
        }
    }
}
