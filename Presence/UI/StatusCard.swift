import PresenceCore
import PresenceLink
import SwiftUI

extension AppModel.Status {
    /// 跟 iPhone、手錶同一套顏色。
    var tint: Color { macPresence.tint }
}

/// 總覽最上面那張：現在怎樣、接下來會怎樣、裝置離多遠。
struct StatusCard: View {
    let model: AppModel
    @Binding var selection: MainView.Section?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StatusHeader(model: model, selection: $selection)
            // 藍牙關著時每台都沒有訊號，畫出來像是都離開了
            if model.hasDevices, !isBluetoothOff {
                ProximityTrack(model: model)
                    .transition(.appear)
            }
        }
        .padding(18)
        .overviewCard()
        .animation(Motion.state, value: isBluetoothOff)
    }

    /// 不看 `model.status`：它每收到一筆訊號就變一次，整張卡會跟著重算。
    private var isBluetoothOff: Bool { ![.poweredOn, .unknown].contains(model.bluetooth.availability) }
}

/// 每秒取一次值再畫。`model.status` 和訊號每收到一筆藍牙訊號就變一次（一秒可能好幾次），直接讀的話整塊都跟著重算；
/// 畫面上的時間與倒數本來就是一秒走一格。按「暫停」「恢復」時 `now` 會一起更新，所以馬上看得到。
struct PerSecond<Value, Content: View>: View {
    let model: AppModel
    let read: (AppModel) -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var latest: Value?

    var body: some View {
        content(latest ?? read(model))
            .onChange(of: model.now, initial: true) { latest = read(model) }
    }
}

private struct StatusHeader: View {
    let model: AppModel
    @Binding var selection: MainView.Section?

    /// 這一秒要畫的東西。
    private struct Snapshot {
        let status: AppModel.Status
        let title: String
        let detail: String?
        /// 倒數的秒數；沒有在倒數是 nil。
        let seconds: Int?
        let lockDelay: TimeInterval
        let isPaused: Bool

        init(_ model: AppModel) {
            status = model.status
            title = model.cardTitle
            detail = model.cardDetail
            seconds = switch status {
            case .leaving(let remaining) where remaining > 0: Int(remaining.rounded(.up))
            case .lockPending(userActive: false): model.secondsUntilLock.map { Int($0.rounded(.up)) }
            default: nil
            }
            lockDelay = model.group.lockDelay
            isPaused = model.isPaused
        }

        var transitionKey: String {
            seconds != nil ? status.symbol : title + (detail ?? "")
        }
    }

    var body: some View {
        PerSecond(model: model, read: Snapshot.init) { row($0) }
    }

    private func row(_ now: Snapshot) -> some View {
        AdaptiveRow(spacing: 16) {
            StatusIcon(status: now.status, lockDelay: now.lockDelay)
            VStack(alignment: .leading, spacing: 3) {
                // 倒數時只讓秒數跳動，其他字不每秒淡入淡出
                Text(now.title)
                    .font(.title2.weight(.semibold))
                    .contentTransition(now.seconds != nil ? .numericText(countsDown: true) : .opacity)
                    .animation(Motion.state, value: now.seconds)
                if let detail = now.detail {
                    Text(detail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) { actions(now) }
                .controlSize(.large)
        }
        // 狀態換了：圖示、文字、按鈕一起漸變；每秒的倒數不算
        .animation(Motion.state, value: now.transitionKey)
    }

    @ViewBuilder
    private func actions(_ now: Snapshot) -> some View {
        switch now.status {
        case .bluetoothUnavailable where model.bluetooth.availability == .poweredOff:
            Button("打開藍牙") { BluetoothSettings.openSwitch() }.buttonStyle(.borderedProminent)
        case .bluetoothUnavailable where model.bluetooth.availability == .unauthorized:
            Button("允許…") { BluetoothSettings.open() }.buttonStyle(.borderedProminent)
        case .needsDevice:
            Button("選擇裝置") { selection = .devices }.buttonStyle(.borderedProminent)
        case .presenting:
            Button("結束簡報", systemImage: "stop.fill") { model.resume() }
        default:
            if !now.isPaused {
                Menu("暫停", systemImage: "pause.fill") { PauseChoices(model: model) }
                    .fixedSize()
            }
        }
        // 暫停中又關了藍牙時，狀態寫的是藍牙，還是要能恢復
        if now.isPaused, !isPresenting(now.status) {
            Button("恢復", systemImage: "play.fill") { model.resume() }
        }
        Button("立即鎖定", systemImage: "lock.fill") { model.lockNow() }
    }

    private func isPresenting(_ status: AppModel.Status) -> Bool {
        if case .presenting = status { true } else { false }
    }
}

/// 狀態圖示；離開中外圈是剩下的時間。
private struct StatusIcon: View {
    let status: AppModel.Status
    let lockDelay: TimeInterval

    var body: some View {
        Image(systemName: status.symbol)
            .font(.system(size: 26, weight: .medium))
            .contentTransition(.symbolEffect(.replace))
            .tintedCircle(status.tint, diameter: 56)
            .overlay {
                if case .leaving(let remaining) = status, lockDelay > 0 {
                    Circle()
                        .inset(by: 1.5)
                        .trim(from: 0, to: remaining / lockDelay)
                        .stroke(status.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 1), value: remaining)
                }
            }
            .accessibilityHidden(true)
    }
}

/// 暫停多久：總覽和選單列用同一組。
struct PauseChoices: View {
    let model: AppModel

    var body: some View {
        Button("15 分鐘") { model.pause(for: 15 * 60) }
        Button("1 小時") { model.pause(for: 60 * 60) }
        Button("4 小時") { model.pause(for: 4 * 60 * 60) }
    }
}
