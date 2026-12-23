#if DEBUG
import AppKit
import SwiftUI

/// 開發用：不開任何視窗、不把 App 叫到前面，把主視窗的每一頁在淺色與深色各畫成一張圖後結束。
/// 改畫面時不必佔用螢幕、也不必有螢幕錄製權限，就能看到結果。
///
///     Presence -PresenceDemo YES -PresenceDemoSnapshot <資料夾> \
///              [-PresenceDemoCase leaving] [-PresenceDemoWindowSize 900x900] \
///              [-PresenceInitialSection overview] [-AppleLanguages '(en)'] \
///              [-PresenceDemoScript YES -PresenceDemoSnapshotDelay 50]
///
/// 視窗放在所有螢幕的範圍之外，畫面上看不到，也不搶焦點。所以打開的開關是灰底（系統只替最前面的視窗上色），看圓點在哪一邊。
/// 沒有標題列，也看不到要捲動才出現的內容；要看長頁面的下半部，把高度調大。
enum DemoSnapshot {
    static func run(model: AppModel, folder: URL) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // 等模擬訊號跑幾秒：「貼近最強」要連續 3 秒才會標出來
        let delay = UserDefaults.standard.double(forKey: "PresenceDemoSnapshotDelay")
        try? await Task.sleep(for: .seconds(delay > 0 ? delay : 5))
        describe(model)
        let only = UserDefaults.standard.string(forKey: "PresenceInitialSection").flatMap(MainView.Section.init(rawValue:))
        var failed = 0
        for section in only.map({ [$0] }) ?? MainView.Section.allCases {
            // 主視窗打開時會讀這個值決定第一頁
            UserDefaults.standard.register(defaults: ["PresenceInitialSection": section.rawValue])
            for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let file = folder.appendingPathComponent("\(section.rawValue)-\(suffix).png")
                guard let png = await image(of: model, appearance: appearance), (try? png.write(to: file)) != nil else {
                    failed += 1
                    continue
                }
                print(file.path)
            }
        }
        exit(failed == 0 ? 0 : 1)
    }

    /// 把目前的句子與狀態印出來，不用看圖就能檢查。
    private static func describe(_ model: AppModel) {
        print("大字：\(model.headline)")
        print("小字：\(model.subheadline ?? "（無）")")
        print("圖示：\(model.status.symbol)")
        if let text = model.missedUnlockText { print("沒解鎖的原因：\(text)") }
        if let message = model.welcomeBack { print("剛回來：\(message.symbol) \(message.text)") }
        if let adjustment = model.lockAdjustment { print("調整建議：\(adjustment)") }
        if model.lockFailed { print("沒有鎖上") }
        if model.isSettingUp {
            print("設定：\(AppModel.SetupStep.allCases.map { "\($0) \(model.isDone($0) ? "完成" : "還沒")" })，最靠近：\(model.closestDeviceID?.uuidString ?? "無")")
        }
        for day in model.log.days() {
            print("\(day.title())：\(day.items.count) 筆，鎖定 \(day.lockCount) 次")
            for entry in day.items.prefix(4) {
                print("  \(entry.message)  \(entry.trace?.lines.map { "\($0.title) \($0.time)" }.joined(separator: "、") ?? "")")
            }
        }
    }

    private static func image(of model: AppModel, appearance: NSAppearance.Name) async -> Data? {
        let size = Demo.windowSize ?? NSSize(width: 900, height: 640)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        window.appearance = NSAppearance(named: appearance)
        let view = NSHostingView(rootView: MainView(model: model).frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.appearsActive, true))
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        // 讓 .task、圖表與進場動畫跑完
        try? await Task.sleep(for: .milliseconds(1200))
        guard let image = capture(window) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// 跟系統要這個視窗的影像。拿自己的視窗不需要螢幕錄製權限；`cacheDisplay` 畫不出側邊欄的玻璃與選取的顏色。
    /// 這個函式新版 SDK 不給直接呼叫（要人改用 ScreenCaptureKit，那個就要權限了），所以動態取得，只有開發版用。
    private static func capture(_ window: NSWindow) -> CGImage? {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        let onlyThisWindow: UInt32 = 1 << 3, ignoreFraming: UInt32 = 1, bestResolution: UInt32 = 1 << 3
        return create(.null, onlyThisWindow, UInt32(window.windowNumber), ignoreFraming | bestResolution)?.takeRetainedValue()
    }
}
#endif
