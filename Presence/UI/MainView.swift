import AppKit
import SwiftUI

struct MainView: View {
    enum Section: String, CaseIterable, Identifiable {
        case overview, devices, lockUnlock, context, deskTime, remote, general, history
        var id: String { rawValue }

        var title: String {
            switch self {
            case .overview: String(localized: "總覽")
            case .devices: String(localized: "靠近感應")
            case .lockUnlock: String(localized: "鎖定與解鎖")
            case .context: String(localized: "情境")
            case .deskTime: String(localized: "在座時間")
            case .remote: String(localized: "iPhone 遙控")
            case .general: String(localized: "一般")
            case .history: String(localized: "紀錄")
            }
        }

        var symbol: String {
            switch self {
            case .overview: "gauge.with.dots.needle.67percent"
            case .devices: "dot.radiowaves.left.and.right"
            case .lockUnlock: "lock.shield"
            case .context: "calendar.badge.clock"
            case .deskTime: "chair"
            case .remote: "iphone.gen3"
            case .general: "gearshape"
            case .history: "clock.arrow.circlepath"
            }
        }
    }

    @Bindable var model: AppModel
    // 啟動參數 -PresenceInitialSection <名稱> 可以指定一開始的頁面（截圖檢查用）
    @State private var selection: Section? = Section(
        rawValue: UserDefaults.standard.string(forKey: "PresenceInitialSection") ?? ""
    ) ?? .overview
    /// 關掉視窗後 SwiftUI 仍留著內容，跟著每秒的時間與訊號一直重畫（實測背景 CPU 從 0.3% 變 2%）。
    /// 關窗時拆掉右邊的內容，重開時停在原本那一頁。只是被別的視窗蓋住時不拆，免得打到一半的密碼不見。
    @State private var windowVisible = true

    /// 放得下最長的頁面名稱：德文、法文、西文比中文長很多，固定 190 會被截成「…」。
    /// 選到的那一列是粗體，用粗體量。另外 68 點是左右留白、圖示與間隔。
    private static let sidebarWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let longest = Section.allCases.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(max(190, (longest + 68).rounded(.up)), 250)
    }()

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $selection) { section in
                Label {
                    Text(section.title)
                } icon: {
                    // 圖示寬度不一，放進一樣寬的框，文字才會對齊
                    Image(systemName: section.symbol).frame(width: 20)
                }
                .tag(section)
            }
            .navigationSplitViewColumnWidth(min: Self.sidebarWidth, ideal: Self.sidebarWidth)
        } detail: {
            if windowVisible {
                page
            } else {
                Color.clear
            }
        }
        .focusedSceneValue(\.mainSection, $selection)
        // 點了「登入密碼好像改過了」的通知
        .sheet(isPresented: $model.showsPasswordEntry) { PasswordSheet(model: model) }
        .onAppear {
            windowVisible = true
            // 畫成圖片時（-PresenceDemoSnapshot）不要冒出 Dock 圖示
            if !Demo.isSnapshotting { NSApp.setActivationPolicy(.regular) }
        }
        .onDisappear {
            windowVisible = false
            NSApp.setActivationPolicy(.accessory)
        }
        // 剛在系統設定允許了什麼，切回來就要看到
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshStatus()
            Task { await model.refreshNotificationStatus() }
        }
    }

    @ViewBuilder
    private var page: some View {
        #if DEBUG
        if let sheet = DemoSheet.current {
            DemoSheetView(sheet: sheet, model: model)
        } else {
            section
        }
        #else
        section
        #endif
    }

    @ViewBuilder
    private var section: some View {
        switch selection ?? .overview {
        case .overview: OverviewView(model: model, selection: $selection)
        case .devices: DevicesView(model: model)
        case .lockUnlock: LockUnlockView(model: model)
        case .context: ContextView(model: model)
        case .deskTime: DeskTimeView(model: model)
        case .remote: RemoteDevicesView(model: model)
        case .general: GeneralView(model: model)
        case .history: HistoryView(log: model.log)
        }
    }
}

extension FocusedValues {
    /// 主視窗現在的頁面，給「前往」選單用。
    @Entry var mainSection: Binding<MainView.Section?>?
}

/// 選單列的「前往」：⌘1 到 ⌘8 換頁，順序跟側邊欄一樣。
struct SectionCommands: Commands {
    @FocusedValue(\.mainSection) private var selection

    var body: some Commands {
        CommandMenu("前往") {
            ForEach(Array(MainView.Section.allCases.enumerated()), id: \.element) { index, section in
                Button(section.title, systemImage: section.symbol) { selection?.wrappedValue = section }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            .disabled(selection == nil)
        }
    }
}
