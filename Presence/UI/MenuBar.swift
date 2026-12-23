import AppKit
import SwiftUI

/// 選單列的圖示都畫進一樣大的框：不同狀態的圖示寬度差很多，直接用的話，狀態一換旁邊的圖示就被推動。
enum MenuBarIcon {
    /// 20 點是為了放得下最寬的那幾個。
    static let size = NSSize(width: 20, height: 16)
    private static var cache: [String: NSImage] = [:]

    static func image(_ symbol: String) -> NSImage {
        if let cached = cache[symbol] { return cached }
        let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        // 系統可能在背景畫這張圖：沒標 @Sendable 的話會在主執行緒檢查時中止整個 App
        let image = NSImage(size: size, flipped: false) { @Sendable frame in
            guard let glyph else { return false }
            // 只縮小、不放大：有幾個比框高一點
            let scale = min(1, frame.width / glyph.size.width, frame.height / glyph.size.height)
            let fitted = NSSize(width: glyph.size.width * scale, height: glyph.size.height * scale)
            glyph.draw(in: NSRect(x: frame.midX - fitted.width / 2, y: frame.midY - fitted.height / 2,
                                  width: fitted.width, height: fitted.height))
            return true
        }
        // 系統依選單列深淺決定顏色
        image.isTemplate = true
        cache[symbol] = image
        return image
    }
}

struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: MenuBarIcon.image(model.menuBarSymbol))
            .accessibilityLabel(Text(verbatim: "Presence"))
            // 選單列圖示一直都在，由它負責在需要時打開主視窗（見 AppInstance.showWindow）
            .onReceive(NotificationCenter.default.publisher(for: AppInstance.showWindow)) { _ in
                openWindow(id: "main")
                NSApp.activate()
            }
    }
}

struct MenuBarMenu: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // 選單沒打開時 SwiftUI 也一直讓它保持最新，所以跟總覽一樣每秒看一次就好
        PerSecond(model: model, read: { ($0.headline, $0.status.symbol) }) { headline, symbol in
            Label(headline, systemImage: symbol)
        }
        if model.hasDevices {
            Text("今天在座 \(DeskTimeView.format(model.deskTime.total(on: model.now, calendar: .current, now: model.now)))")
        }
        Divider()
        Button("立即鎖定", systemImage: "lock.fill") { model.lockNow() }
            .keyboardShortcut("l")
        if model.isPresenting {
            Button("結束簡報", systemImage: "stop.circle") { model.resume() }
        } else if model.isPaused {
            // 暫停到幾點，第一行已經寫了
            Button("恢復自動鎖定與解鎖", systemImage: "play.circle") { model.resume() }
        } else {
            Menu("暫停", systemImage: "pause.circle") { PauseChoices(model: model) }
        }
        Divider()
        Toggle("離開時自動鎖定", isOn: $model.preferences.lockEnabled)
        Toggle("回來時自動解鎖", isOn: $model.preferences.unlockEnabled)
        Divider()
        Button("打開 Presence…", systemImage: "macwindow") {
            openWindow(id: "main")
            NSApp.activate()
        }
        .keyboardShortcut(",")
        Button("檢查更新…", systemImage: "arrow.triangle.2.circlepath") { Updater.shared.checkForUpdates() }
        Button("結束 Presence", systemImage: "power") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
