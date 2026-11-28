import Charts
import PresenceCore
import PresenceLink
import SwiftUI

struct OverviewView: View {
    let model: AppModel
    @Binding var selection: MainView.Section?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !model.pendingSetup.isEmpty {
                    SetupChecklist(model: model, selection: $selection)
                        .transition(.appear)
                }
                StatusHeader(model: model)
                if model.automation.isBlockedByFailures {
                    BlockedUnlockRow(model: model)
                        .transition(.appear)
                }
                if UnlockSecurityRow.isShown(for: model) {
                    UnlockSecurityRow(model: model, selection: $selection)
                        .transition(.appear)
                }
                switch model.preferences.devices.count {
                case 0: SignalChart(model: model, device: nil)
                case 1: SignalChart(model: model, device: model.preferences.devices[0])
                default: CombinedSignalChart(model: model)
                }
                RecentEvents(log: model.log, selection: $selection)
            }
            .padding(24)
            // 設定做完、解鎖被停用：整塊出現或消失時，下面的內容滑過去，不要跳
            .animation(Motion.state, value: model.pendingSetup)
            .animation(Motion.state, value: model.automation.isBlockedByFailures)
            .animation(Motion.state, value: UnlockSecurityRow.isShown(for: model))
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("總覽")
    }
}

// MARK: - 狀態

extension AppModel.Status {
    var tint: Color {
        switch self {
        case .near: .green
        case .leaving: .orange
        case .away: .secondary
        case .waiting: .secondary
        case .paused, .presenting: .blue
        case .suspended, .lockPending: .orange
        case .needsDevice, .bluetoothUnavailable: .yellow
        }
    }
}

private struct StatusHeader: View {
    let model: AppModel

    var body: some View {
        let status = model.status
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: status.symbol)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(status.tint)
                .frame(width: 60, height: 60)
                .background(status.tint.opacity(0.15), in: .circle)
                .overlay {
                    // 離開中：剩下的時間畫成一圈，一眼看出還有幾秒鎖定
                    if case .leaving(let remaining) = status, model.group.lockDelay > 0 {
                        Circle()
                            .trim(from: 0, to: remaining / model.group.lockDelay)
                            .stroke(status.tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 1), value: remaining)
                    }
                }
                .contentTransition(.symbolEffect(.replace))

            VStack(alignment: .leading, spacing: 4) {
                // 離開中只讓秒數跳動，標題其他字不每秒淡入淡出
                Text(title)
                    .font(.title2.weight(.semibold))
                    .contentTransition(leavingSeconds != nil ? .numericText(countsDown: true) : .opacity)
                    .animation(Motion.state, value: leavingSeconds)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack {
                if model.isPaused {
                    if model.isPresenting {
                        Button("結束簡報", systemImage: "stop.fill") { model.resume() }
                    } else {
                        Button("恢復自動鎖定與解鎖", systemImage: "play.fill") { model.resume() }
                    }
                } else {
                    Menu("暫停", systemImage: "pause.fill") {
                        Button("15 分鐘") { model.pause(for: 15 * 60) }
                        Button("1 小時") { model.pause(for: 60 * 60) }
                        Button("4 小時") { model.pause(for: 4 * 60 * 60) }
                    }
                    .fixedSize()
                    // 暫停才需要裝置；立即鎖定隨時都能按（跟選單列一樣）
                    .disabled(!model.hasDevices)
                }
                Button("立即鎖定", systemImage: "lock.fill") { model.lockNow() }
            }
            .controlSize(.large)
        }
        .padding(16)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
        // 狀態換了（在附近、離開中、已暫停）：圖示顏色、文字、按鈕一起漸變；離開中每秒的倒數不算
        .animation(Motion.state, value: titleKey)
        .animation(Motion.state, value: model.isPaused)
    }

    /// 離開中倒數的秒數；不是離開中就是 nil。
    private var leavingSeconds: Int? {
        if case .leaving(let remaining) = model.status { return Int(remaining.rounded(.up)) }
        return nil
    }

    /// 決定整個狀態列要不要漸變：跟標題一樣，但離開中的秒數不算（只有秒數自己跳動）。
    private var titleKey: String {
        leavingSeconds != nil ? "leaving \(model.subject)" : title
    }

    private var title: String {
        let status = model.status
        guard model.hasDevices else { return status.title }
        if status == .near {
            return String(localized: "\(AppModel.list(model.nearDeviceNames)) 在附近")
        }
        return "\(model.subject) \(status.title)"
    }

    private var detail: String {
        if case .paused(let until) = model.status {
            return String(localized: "自動鎖定與解鎖暫停到 \(until.formatted(date: .omitted, time: .shortened))")
        }
        if case .presenting(let until) = model.status {
            return String(localized: "從 iPhone 或手錶簡報中，自動鎖定與解鎖暫停到 \(until.formatted(date: .omitted, time: .shortened))")
        }
        let p = model.preferences
        var parts = p.devices.map { device in
            let rssi = model.smoothedRSSI(for: device.id).map { "\($0) dBm" } ?? String(localized: "沒有訊號")
            return "\(device.displayName) \(rssi)"
        }
        if !p.lockEnabled { parts.append(String(localized: "不自動鎖定")) }
        if !p.unlockEnabled { parts.append(String(localized: "不自動解鎖")) }
        if p.activeMode { parts.append(String(localized: "主動模式")) }
        if model.automation.manualHold { parts.append(String(localized: "手動鎖定中")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 自動解鎖停用

/// 連續解鎖失敗兩次後就停用，免得密碼錯誤一直累積；直接在總覽說明並提供恢復。
private struct BlockedUnlockRow: View {
    let model: AppModel
    @State private var showingPassword = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).frame(width: 18)
            Text("自動解鎖已停止。改過登入密碼的話，請重新輸入密碼")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("重新輸入密碼…") { showingPassword = true }
            Button("恢復自動解鎖") { model.resumeAutoUnlock() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.red.opacity(0.1), in: .rect(cornerRadius: 10))
        .sheet(isPresented: $showingPassword) { PasswordSheet(model: model) }
    }
}

// MARK: - 解鎖的安全性

/// 自動輸入密碼前有沒有加密確認、iPhone 現在連著沒有。
private struct UnlockSecurityRow: View {
    let model: AppModel
    @Binding var selection: MainView.Section?

    static func isShown(for model: AppModel) -> Bool {
        let p = model.preferences
        return p.unlockEnabled && p.unlockMode == .typePassword && model.hasDevices
    }

    var body: some View {
        let p = model.preferences
        if Self.isShown(for: model) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 18)
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if model.link.devices.isEmpty {
                    Button("配對 iPhone") { selection = .remote }
                } else if !p.requireCompanionConfirmation {
                    // iPhone 現在連著才一鍵打開；沒連著（藍牙關、iPhone 不在身邊）時打開，
                    // 自動解鎖會一直等不到確認而失敗，改到「鎖定與解鎖」頁看清楚再決定
                    if connectedNames.isEmpty {
                        Button("設定") { selection = .lockUnlock }
                    } else {
                        Button("打開加密確認") { model.preferences.requireCompanionConfirmation = true }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(tint.opacity(0.1), in: .rect(cornerRadius: 10))
        }
    }

    private var connectedNames: [String] {
        Array(Set(model.link.connected.values)).sorted()
    }

    private var symbol: String {
        guard model.requiresCompanionConfirmation else { return "shield" }
        return connectedNames.isEmpty ? "lock.trianglebadge.exclamationmark" : "lock.shield.fill"
    }

    private var tint: Color {
        guard model.requiresCompanionConfirmation else { return .secondary }
        return connectedNames.isEmpty ? .orange : .green
    }

    private var message: String {
        if model.link.devices.isEmpty {
            return String(localized: "配對 iPhone 可加上加密確認，比較安全")
        }
        guard model.requiresCompanionConfirmation else {
            return String(localized: "iPhone 加密確認已關閉")
        }
        if connectedNames.isEmpty {
            return String(localized: "iPhone 沒連上：回來時要用 Apple Watch、Touch ID 或密碼")
        }
        return String(localized: "自動解鎖前會先請 \(AppModel.list(connectedNames)) 加密確認")
    }
}

// MARK: - 訊號圖

private struct SignalChart: View {
    let model: AppModel
    let device: MonitoredDevice?

    var body: some View {
        let p = model.preferences
        let end = model.now
        let samples = device.flatMap { model.samples[$0.id] } ?? []
        let smoothed = device.flatMap { model.smoothed[$0.id] } ?? []
        VStack(alignment: .leading, spacing: 8) {
            Text(device.map { String(localized: "\($0.displayName)：最近 3 分鐘的訊號") } ?? String(localized: "最近 3 分鐘的訊號")).font(.headline)
            Chart {
                ForEach(samples) { point in
                    PointMark(x: .value("時間", point.date), y: .value("RSSI", point.rssi))
                        .symbolSize(10)
                        .foregroundStyle(.secondary.opacity(0.35))
                }
                ForEach(smoothed) { point in
                    LineMark(x: .value("時間", point.date), y: .value("濾波後", point.rssi))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(.tint)
                }
                if let device, p.unlockEnabled {
                    RuleMark(y: .value("解鎖門檻", device.unlockRSSI))
                        .foregroundStyle(.green)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .leading) {
                            Text("解鎖 \(device.unlockRSSI)").font(.caption2).foregroundStyle(.green)
                        }
                }
                if let device, p.lockEnabled {
                    RuleMark(y: .value("鎖定門檻", device.lockRSSI))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .bottom, alignment: .leading) {
                            Text("鎖定 \(device.lockRSSI)").font(.caption2).foregroundStyle(.orange)
                        }
                }
            }
            .chartXScale(domain: end.addingTimeInterval(-180)...end)
            .chartYScale(domain: -100 ... -30)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute)) {
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartYAxis {
                AxisMarks(values: [-100, -90, -80, -70, -60, -50, -40, -30]) {
                    AxisGridLine()
                    AxisValueLabel()
                }
            }
            .chartPlotStyle { $0.clipped() }
            .frame(height: 200)
            .overlay {
                if samples.isEmpty {
                    Text(device == nil ? String(localized: "加入裝置後會在這裡顯示訊號") : String(localized: "還沒有收到訊號"))
                        .foregroundStyle(.secondary)
                }
            }
            Text("線高於綠線解鎖，低於橘線一段時間鎖定")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}

/// 兩台以上的裝置畫在同一張圖，每台一種顏色；門檻都一樣才畫門檻線。
private struct CombinedSignalChart: View {
    let model: AppModel

    var body: some View {
        let p = model.preferences
        let end = model.now
        let unlock = Set(p.devices.map(\.unlockRSSI))
        let lock = Set(p.devices.map(\.lockRSSI))
        VStack(alignment: .leading, spacing: 8) {
            Text("最近 3 分鐘的訊號").font(.headline)
            Chart {
                ForEach(p.devices) { device in
                    ForEach(model.samples[device.id] ?? []) { point in
                        PointMark(x: .value("時間", point.date), y: .value("RSSI", point.rssi))
                            .symbolSize(10)
                            .foregroundStyle(by: .value("裝置", device.displayName))
                            .opacity(0.3)
                    }
                    ForEach(model.smoothed[device.id] ?? []) { point in
                        LineMark(x: .value("時間", point.date), y: .value("濾波後", point.rssi),
                                 series: .value("裝置", device.displayName))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(by: .value("裝置", device.displayName))
                    }
                }
                if p.unlockEnabled, unlock.count == 1, let value = unlock.first {
                    RuleMark(y: .value("解鎖門檻", value))
                        .foregroundStyle(.green)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                if p.lockEnabled, lock.count == 1, let value = lock.first {
                    RuleMark(y: .value("鎖定門檻", value))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
            }
            .chartXScale(domain: end.addingTimeInterval(-180)...end)
            .chartYScale(domain: -100 ... -30)
            .chartLegend(position: .top, alignment: .leading)
            .chartPlotStyle { $0.clipped() }
            .frame(height: 220)
            Text(unlock.count == 1 && lock.count == 1
                 ? String(localized: "綠色虛線是解鎖門檻，橘色虛線是鎖定門檻")
                 : String(localized: "各裝置門檻不同，到「鎖定與解鎖」查看"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}

// MARK: - 最近事件

private struct RecentEvents: View {
    let log: EventLog
    @Binding var selection: MainView.Section?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近的事件").font(.headline)
                Spacer()
                Button("查看全部") { selection = .history }
                    .buttonStyle(.link)
            }
            let recent = Array(log.entries.suffix(5).reversed())
            if recent.isEmpty {
                Text("還沒有事件").foregroundStyle(.secondary)
            }
            ForEach(recent) { entry in
                EventRow(entry: entry)
                    .transition(.appear)
            }
        }
        // 新事件出現
        .animation(Motion.state, value: log.entries.last?.id)
        .padding(16)
        .background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}

struct EventRow: View {
    let entry: EventLog.Entry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: entry.kind.symbol)
                .foregroundStyle(entry.kind.tint)
                .frame(width: 18)
            Text(entry.message)
            Spacer(minLength: 12)
            Text(entry.date, format: .relative(presentation: .named))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

extension EventLog.Kind {
    var tint: Color {
        switch self {
        case .locked: .orange
        case .unlocked: .green
        case .manualUnlock: .blue
        case .intruded: .orange
        case .unlockFailed: .red
        case .warning: .yellow
        case .info: .secondary
        }
    }
}

// MARK: - 設定清單

private struct SetupChecklist: View {
    let model: AppModel
    @Binding var selection: MainView.Section?
    @State private var showingPassword = false
    @State private var moving = false
    @State private var moveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("還差幾步就能開始使用", systemImage: "checklist")
                .font(.headline)
            ForEach(model.pendingSetup) { item in
                row(item)
                if item != model.pendingSetup.last { Divider() }
            }
        }
        .padding(16)
        .background(.yellow.opacity(0.12), in: .rect(cornerRadius: 14))
        .sheet(isPresented: $showingPassword) { PasswordSheet(model: model) }
    }

    @ViewBuilder
    private func row(_ item: AppModel.SetupItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title(item)).fontWeight(.medium)
                Text(detail(item)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            actions(item)
        }
    }

    private func title(_ item: AppModel.SetupItem) -> String {
        switch item {
        case .bluetooth: String(localized: "允許使用藍牙")
        case .device: String(localized: "選擇用來感應的裝置")
        case .accessibility: String(localized: "允許輔助使用")
        case .password: String(localized: "設定登入密碼")
        case .legacyApp: String(localized: "結束舊版 BLEUnlock")
        case .location: String(localized: "移到「應用程式」資料夾")
        }
    }

    private func detail(_ item: AppModel.SetupItem) -> String {
        switch item {
        case .bluetooth: String(localized: "到「系統設定 › 隱私權與安全性 › 藍牙」打開 Presence")
        case .device: String(localized: "通常是 iPhone，也可加上 Apple Watch")
        case .accessibility: String(localized: "到「系統設定 › 隱私權與安全性 › 輔助使用」打開 Presence")
        case .password: String(localized: "驗證後存進鑰匙圈，自動解鎖時輸入")
        case .legacyApp: String(localized: "兩個同時執行會互相干擾，請先在舊版關掉「登入時啟動」")
        case .location:
            moveError ?? String(localized: "Presence 目前在「\(InstallLocation.currentFolder)」。不在「應用程式」資料夾時，Mac 睡眠後可能被系統結束，登入時也可能開不起來。")
        }
    }

    @ViewBuilder
    private func actions(_ item: AppModel.SetupItem) -> some View {
        switch item {
        case .bluetooth:
            Button("打開設定") { BluetoothSettings.open() }
        case .device:
            HStack {
                if LegacyBLEUnlock.hasSettings {
                    Button("沿用 BLEUnlock 的設定") { model.importLegacySettings() }
                }
                Button("選擇裝置") { selection = .devices }
            }
        case .accessibility:
            Button("允許…") { Accessibility.allow() }
        case .password:
            Button("設定密碼…") { showingPassword = true }
        case .legacyApp:
            Button("結束舊版") { model.quitLegacyApp() }
        case .location:
            HStack {
                Button("不要再提醒") { model.dismissedLocationReminder = true }
                Button("移過去並重新開啟") {
                    moving = true
                    Task {
                        moveError = await model.moveToApplications()
                        moving = false
                    }
                }
                .disabled(moving)
            }
        }
    }
}
