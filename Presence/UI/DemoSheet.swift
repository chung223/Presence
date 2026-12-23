#if DEBUG
import PresenceCore
import PresenceLink
import SwiftUI

/// 開發用：快照（`-PresenceDemoSnapshot`）畫不到彈出的視窗，加 `-PresenceDemoSheet <名稱>` 就把它畫在右邊的內容區。
enum DemoSheet: String {
    case sitting, ready, walking, back, result, similar, password
    /// 設定做到第二步、第三步、全部做完。
    case setupUnlock, setupStart, setupDone
    /// 回來時的小膠囊，四種句子。
    case welcome

    static let current = Demo.isActive ? DemoSheet(rawValue: UserDefaults.standard.string(forKey: "PresenceDemoSheet") ?? "") : nil
}

struct DemoSheetView: View {
    let sheet: DemoSheet
    let model: AppModel
    private let start = Date()

    var body: some View {
        Group {
            switch sheet {
            case .sitting, .ready, .walking, .back, .result, .similar:
                let (run, now) = calibration
                CalibrationSteps(devices: Demo.preferences.devices, run: run, now: now, start: {}, retry: {}, apply: {}, cancel: {})
                    .fixedSize()
                    .background(.background, in: .rect(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
            case .password:
                PasswordSheet(model: model)
                    .background(.background, in: .rect(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
            case .setupUnlock, .setupStart:
                ScrollView { SetupGuide(model: model, selection: .constant(.overview)).padding(24) }
                    .onAppear {
                        if !model.hasDevices { model.preferences.devices = [MonitoredDevice(id: Demo.iPhoneID, name: "iPhone")] }
                        if sheet == .setupStart { model.preferences.unlockMode = .handOff }
                    }
            case .setupDone:
                SetupFinishedCard {}.padding(24)
            case .welcome:
                VStack(spacing: 16) {
                    WelcomeBackLabel(message: .away(23 * 60))
                    WelcomeBackLabel(message: .someoneUnlocked)
                    WelcomeBackLabel(message: .lowBattery(12))
                    WelcomeBackLabel(message: .phoneNotConnected)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 真的餵訊號進去，停在要看的那一刻。
    private var calibration: (CalibrationRun, Date) {
        let ids = [Demo.iPhoneID, Demo.watchID]
        var now = start
        var run = CalibrationRun(devices: ids, at: now)
        func feed(_ seconds: Int, _ phone: Int, _ watch: Int) {
            for second in 0..<seconds {
                now += 1
                run.record(device: ids[0], rssi: phone + second % 3, at: now)
                if second.isMultiple(of: 2) { run.record(device: ids[1], rssi: watch + second % 3, at: now) }
                run.tick(at: now)
            }
        }
        feed(sheet == .sitting ? 8 : 20, -54, -60)
        if sheet == .sitting || sheet == .ready { return (run, now) }
        run.startWalking(at: now)
        let far = sheet == .similar ? -57 : -84
        feed(sheet == .walking ? 6 : 24, far, far - 6)
        if sheet == .walking || sheet == .back { return (run, now) }
        feed(90, sheet == .similar ? -57 : -54, sheet == .similar ? -62 : -60)
        return (run, now)
    }
}
#endif
