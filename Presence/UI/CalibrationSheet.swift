import AppKit
import PresenceCore
import PresenceLink
import SwiftUI

/// 量「離多遠算離開」：坐好、走到門口再走回來，一個人就能做完。期間不會自動上鎖（見 `AppModel.beginCalibration`）。
struct CalibrationSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CalibrationSteps(devices: model.preferences.devices, run: model.calibration, now: model.now,
                         start: { model.startCalibrationWalk() },
                         retry: { model.beginCalibration() },
                         apply: {
                             model.applyCalibration()
                             dismiss()
                         },
                         cancel: { dismiss() })
            .onAppear { model.beginCalibration() }
            .onDisappear { model.endCalibration() }
    }
}

/// 只負責畫：進度與結果都從 `CalibrationRun` 來。
struct CalibrationSteps: View {
    let devices: [MonitoredDevice]
    let run: CalibrationRun?
    let now: Date
    let start: () -> Void
    let retry: () -> Void
    let apply: () -> Void
    let cancel: () -> Void
    @State private var showsNumbers = false
    /// 這一趟叮過了沒，一趟只叮一次。
    @State private var hasChimed = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch run?.phase ?? .sitting {
                case .sitting: sitting
                case .readyToWalk: ready
                case .walking: walking
                case .finished: finished
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            HStack(spacing: 8) {
                Spacer()
                buttons
            }
            .controlSize(.large)
        }
        .padding(24)
        // 每一步一樣高，視窗才不會一直變大變小；結果有好幾台時才加高
        .frame(width: 520)
        .frame(minHeight: 420)
        .animation(Motion.state, value: run?.phase)
        .animation(Motion.state, value: canWalkBack)
        // 人在門口看不到螢幕，用聲音告訴他可以回來了
        .onChange(of: canWalkBack) { _, ready in
            if ready { chime() }
        }
        .onChange(of: run?.phase) { old, new in
            if new == .walking { hasChimed = false }
            // 訊號一直差不多時，時間到就直接出結果，沒有「可以走回來了」那一步；人還在門口等那一聲
            if old == .walking, new == .finished { chime() }
        }
    }

    private func chime() {
        guard !hasChimed else { return }
        hasChimed = true
        NSSound(named: "Glass")?.play()
    }

    private var canWalkBack: Bool { run?.canWalkBack(at: now) ?? false }

    @ViewBuilder
    private var buttons: some View {
        switch run?.phase ?? .sitting {
        case .sitting, .walking:
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        case .readyToWalk:
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button("開始", action: start).keyboardShortcut(.defaultAction)
        case .finished:
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            if canApply {
                Button("再量一次", action: retry)
                Button("就用這個", action: apply).keyboardShortcut(.defaultAction)
            } else {
                Button("再量一次", action: retry).keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: 坐好、走一趟

    private var sitting: some View {
        CalibrationPicture(symbol: "chair", tint: Palette.accent, title: "坐好別動",
                           detail: run?.isTakingLong(at: now) == true ? "手錶比較慢，再等一下" : "手機放平常的地方，手錶戴著") {
            HStack(spacing: 28) {
                ForEach(devices) { device in
                    let collected = run?.collected(for: device.id) ?? 0
                    CollectingRing(device: device, share: Double(collected) / Double(CalibrationRun.neededSamples))
                }
            }
        }
    }

    private var ready: some View {
        CalibrationPicture(symbol: "figure.walk", tint: Palette.leaving, title: "走到門口站 10 秒，再走回來",
                           detail: "手機帶著走，聽到叮一聲就可以回來") { EmptyView() }
    }

    private var walking: some View {
        CalibrationPicture(symbol: canWalkBack ? "figure.walk.arrival" : "figure.walk.departure",
                           tint: canWalkBack ? Palette.near : Palette.leaving,
                           title: canWalkBack ? "可以走回來了" : "走到門口，站著等叮一聲",
                           detail: canWalkBack ? "坐下就好" : "這段時間 Mac 不會上鎖") { EmptyView() }
    }

    // MARK: 結果

    private var results: [(device: MonitoredDevice, result: CalibrationRun.DeviceResult)] {
        devices.compactMap { device in run?.result(for: device.id).map { (device, $0) } }
    }

    private var canApply: Bool {
        results.contains { if case .thresholds = $0.result.outcome { true } else { false } }
    }

    @ViewBuilder
    private var finished: some View {
        if canApply {
            VStack(alignment: .leading, spacing: 18) {
                Text("量好了").font(.title2.weight(.semibold))
                ForEach(results, id: \.device.id) { row in
                    ResultRow(device: row.device, result: row.result)
                }
                if results.contains(where: \.result.farMayNotLock) {
                    Text("站在門口還不一定會鎖，再走遠一點量會更準").foregroundStyle(.secondary)
                }
                DisclosureGroup("數值", isExpanded: $showsNumbers) { numbers }
                    .disclosureGroupStyle(RowDisclosureStyle())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if results.contains(where: { $0.result.outcome == .tooSimilar }) {
            CalibrationPicture(symbol: "figure.walk", tint: Palette.warn, title: "這兩個地方訊號差不多",
                               detail: "走遠一點再試，例如走出房門") { EmptyView() }
        } else {
            CalibrationPicture(symbol: "antenna.radiowaves.left.and.right.slash", tint: Palette.warn, title: "沒有收到訊號",
                               detail: "把手機放在旁邊、藍牙打開，再試一次") { EmptyView() }
        }
    }

    private var numbers: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
            GridRow {
                Text("裝置")
                Text("座位")
                Text("門口")
                Text("解鎖")
                Text("鎖定")
            }
            ForEach(results, id: \.device.id) { row in
                GridRow {
                    Text(row.device.displayName).lineLimit(1)
                    number(row.result.near)
                    number(row.result.far)
                    if case .thresholds(let unlock, let lock) = row.result.outcome {
                        number(unlock)
                        number(lock)
                    } else {
                        number(nil)
                        number(nil)
                    }
                }
            }
        }
        .font(.callout)
        .monospacedDigit()
        .padding(.leading, 20)
    }

    private func number(_ value: Int?) -> some View {
        Text(verbatim: value.map { "\($0) dBm" } ?? "—")
    }
}

/// 一張大圖、一句話，下面最多一點補充。
private struct CalibrationPicture<Extra: View>: View {
    let symbol: String
    let tint: Color
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @ViewBuilder let extra: Extra

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: symbol)
                .font(.system(size: 60, weight: .regular))
                .contentTransition(.symbolEffect(.replace))
                .tintedCircle(tint, diameter: 124)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title).font(.title.weight(.semibold))
                Text(detail).font(.title3).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            extra
        }
    }
}

/// 收到幾筆就畫多少，收滿變成打勾。
private struct CollectingRing: View {
    let device: MonitoredDevice
    let share: Double

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: share >= 1 ? "checkmark" : DeviceIcon.symbol(for: device.name))
                .font(.system(size: 18, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(share >= 1 ? Palette.near : .secondary)
                .frame(width: 44, height: 44)
                .overlay {
                    Circle().inset(by: 1.5).stroke(.quaternary, lineWidth: 3)
                    Circle()
                        .inset(by: 1.5)
                        .trim(from: 0, to: share)
                        .stroke(Palette.near, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .animation(Motion.state, value: share)
            Text(device.displayName)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 120)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(device.displayName)
        .accessibilityValue(share.formatted(.percent.precision(.fractionLength(0))))
    }
}

/// 一台裝置的結果：座位和門口在尺上的位置。
private struct ResultRow: View {
    let device: MonitoredDevice
    let result: CalibrationRun.DeviceResult

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(device.displayName).font(.headline)
            switch result.outcome {
            case .thresholds(let unlock, let lock):
                let scale = ProximityScale(unlockRSSI: unlock, lockRSSI: lock)
                DistanceRuler(points: [
                    .init(id: "near", name: String(localized: "座位"), symbol: "chair", rssi: result.near, scale: scale),
                    .init(id: "far", name: String(localized: "門口"), symbol: "door.left.hand.open", rssi: result.far, scale: scale),
                ], active: nil)
            case .tooSimilar:
                Text("兩個地方訊號差不多，維持原本的設定").foregroundStyle(.secondary)
            case .notHeard:
                Text("沒有收到訊號，維持原本的設定").foregroundStyle(.secondary)
            }
        }
    }
}
