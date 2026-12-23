import PresenceCore
import PresenceLink
import SwiftUI

struct DevicesView: View {
    @Bindable var model: AppModel
    /// 附近裝置的顯示順序：進頁面時依訊號排一次，之後新出現的接在後面，不再每秒重排（免得按「加入」按到別台）。
    @State private var nearbyOrder: [UUID] = []
    /// 按了「移除」、還可以復原的裝置。離開這一頁才寫進紀錄。
    @State private var removed: [UUID: MonitoredDevice] = [:]
    /// 每次移除前整份清單（含還能復原的）的順序：移除多台再各自復原，也能照原本的相對順序插回。
    @State private var displayOrder: [UUID] = []

    var body: some View {
        let monitored = Set(model.preferences.devices.map(\.id))
        let candidates = orderedCandidates(excluding: monitored.union(removed.keys))
        Form {
            Section {
                if rows.isEmpty {
                    Text("還沒有用來感應的裝置，從下面的列表加入").foregroundStyle(.secondary)
                }
                ForEach(rows) { device in
                    if removed[device.id] != nil {
                        RemovedDeviceRow(device: device) { restore(device.id) }
                    } else {
                        MonitoredDeviceRow(device: device, current: model.bluetooth.nearby.first { $0.id == device.id },
                                           name: nameBinding(device.id)) { remove(device.id) }
                    }
                }
                if model.preferences.devices.count > 1 {
                    Picker("多台裝置時", selection: $model.preferences.devicePolicy) {
                        Text("任一台在附近就算我在").tag(PresenceGroup.Policy.anyNear)
                        Text("每一台都要在附近").tag(PresenceGroup.Policy.allNear)
                    }
                }
            } header: {
                Text("用來感應的裝置")
            } footer: {
                if model.preferences.devices.count > 1 {
                    Notes(
                        ("rectangle.stack", "任一台在附近就算你在，全部離開才鎖定"),
                        ("exclamationmark.shield", "選「每一台都要在附近」更嚴格"),
                        ("figure.walk", "離多遠算離開，在「鎖定與解鎖」設定")
                    )
                } else {
                    Notes(("figure.walk", "離多遠算離開，在「鎖定與解鎖」設定"))
                }
            }

            Section {
                if candidates.isEmpty {
                    LabeledContent {
                        switch model.bluetooth.availability {
                        case .poweredOff: Button("打開設定") { BluetoothSettings.openSwitch() }
                        case .unauthorized: Button("打開設定") { BluetoothSettings.open() }
                        default: EmptyView()
                        }
                    } label: {
                        Text(model.bluetooth.availability == .poweredOn ? String(localized: "正在掃描…") : String(localized: "藍牙\(model.bluetooth.availability.description)"))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(candidates) { device in
                    // 選了裝置之後就不再比誰最靠近，留著的是舊答案
                    DeviceRow(device: device, isClosest: !model.hasDevices && device.id == model.closestDeviceID) { model.addDevice(device) }
                }
            } header: {
                HStack {
                    Text("附近的裝置")
                    Spacer()
                    Toggle("顯示未命名裝置", isOn: $model.preferences.showUnnamedDevices)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                }
            } footer: {
                Notes(
                    ("arrow.left.and.right", "拿著裝置靠近或遠離，訊號跟著變的就是它"),
                    ("person.crop.circle", "iPhone、Apple Watch 要登入同一個 Apple 帳號"),
                    ("exclamationmark.triangle", "其他廠牌的裝置若會換藍牙位址，無法持續追蹤")
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle("靠近感應")
        // 按「移除」或「復原」：那一列淡掉或恢復
        .animation(Motion.state, value: Set(removed.keys))
        .animation(Motion.state, value: model.closestDeviceID)
        .onAppear { nearbyOrder = model.bluetooth.nearby.map(\.id) }
        .onChange(of: model.bluetooth.nearby.map(\.id)) { _, ids in
            let known = Set(nearbyOrder)
            nearbyOrder += ids.filter { !known.contains($0) }
        }
        .onDisappear {
            for device in removed.values { model.confirmRemoval(of: device) }
            removed = [:]
            displayOrder = []
        }
    }

    /// 監控中的裝置，加上還能復原的（放回原本的位置）。照 `displayOrder` 排；之後才加入的不在裡面，接在後面。
    private var rows: [MonitoredDevice] {
        let current = model.preferences.devices
        let list = current + removed.values.filter { device in !current.contains { $0.id == device.id } }
        let rank = Dictionary(displayOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return list.enumerated().sorted {
            (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
    }

    private func orderedCandidates(excluding hidden: Set<UUID>) -> [BluetoothMonitor.NearbyDevice] {
        let visible = model.bluetooth.nearby.filter {
            !hidden.contains($0.id) && (model.preferences.showUnnamedDevices || $0.name != nil)
        }
        let rank = Dictionary(nearbyOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // 還沒排進順序的（同一秒才出現）放最後
        return visible.enumerated().sorted {
            (rank[$0.element.id] ?? Int.max, $0.offset) < (rank[$1.element.id] ?? Int.max, $1.offset)
        }.map(\.element)
    }

    private func remove(_ id: UUID) {
        let order = rows.map(\.id)
        guard let taken = model.takeDevice(id) else { return }
        displayOrder = order
        removed[id] = taken.device
    }

    /// 插回的位置：清單裡原本排在它前面、現在還在的裝置有幾台。
    private func restore(_ id: UUID) {
        guard let device = removed.removeValue(forKey: id) else { return }
        let before = Set(displayOrder.prefix { $0 != id })
        let index = model.preferences.devices.filter { before.contains($0.id) }.count
        model.restoreDevice(device, at: index)
    }

    private func nameBinding(_ id: UUID) -> Binding<String> {
        Binding(get: { model.preferences.device(id)?.name ?? "" },
                set: { model.preferences.rename(id, to: $0) })
    }
}

private struct MonitoredDeviceRow: View {
    let device: MonitoredDevice
    let current: BluetoothMonitor.NearbyDevice?
    @Binding var name: String
    let remove: () -> Void
    @State private var hovering = false
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 12) {
            DeviceGlyph(name: device.name)
            // 滑過時顯示外框，讓人知道名稱可以改
            TextField("名稱", text: $name, prompt: Text(MonitoredDevice.unnamed))
                .textFieldStyle(.plain)
                // 表單會把「名稱」這個標籤顯示在左邊、把真正的名稱推到右邊：藏掉標籤，名稱靠左
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(.separator, lineWidth: 1)
                        .opacity(hovering || editing ? 1 : 0)
                }
                .focused($editing)
                .onHover { hovering = $0 }
                .padding(.horizontal, -6)
                .help(device.id.uuidString)
            Spacer()
            if current == nil {
                Text("不在範圍內").foregroundStyle(.secondary)
            }
            SignalBars(rssi: current?.rssi)
            Button("移除", role: .destructive, action: remove)
        }
    }
}

/// 剛移除的裝置：原地變淡，可以復原；門檻等設定都還留著。
private struct RemovedDeviceRow: View {
    let device: MonitoredDevice
    let restore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Group {
                DeviceGlyph(name: device.name)
                Text(device.displayName)
            }
            .opacity(0.4)
            Spacer()
            Text("已移除").foregroundStyle(.secondary)
            Button("復原", action: restore)
        }
    }
}

private struct DeviceRow: View {
    let device: BluetoothMonitor.NearbyDevice
    /// 還沒選過裝置時，明顯最靠近的那一台。
    let isClosest: Bool
    let add: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            DeviceGlyph(name: device.name)
            Text(device.name ?? String(localized: "未命名裝置"))
                .foregroundStyle(device.name == nil ? .secondary : .primary)
                .help(device.id.uuidString)
            Spacer()
            if isClosest {
                Text("最靠近").foregroundStyle(Palette.near).transition(.opacity)
            }
            SignalBars(rssi: device.rssi)
            Button("加入", action: add)
        }
    }
}

private struct DeviceGlyph: View {
    let name: String?

    var body: some View {
        Image(systemName: DeviceIcon.symbol(for: name))
            .font(.system(size: 16))
            .foregroundStyle(.secondary)
            .frame(width: 24)
            .accessibilityHidden(true)
    }
}

/// 訊號格，跟手機右上角一樣看法。數字平常用不到，停在上面才看得到。
struct SignalBars: View {
    let rssi: Int?

    private var level: Int {
        guard let rssi else { return 0 }
        switch rssi {
        case (-55)...: return 4
        case (-67)...: return 3
        case (-78)...: return 2
        default: return 1
        }
    }

    private var description: String {
        switch level {
        case 4: String(localized: "訊號很強")
        case 2, 3: String(localized: "訊號普通")
        case 1: String(localized: "訊號很弱")
        default: String(localized: "沒有訊號")
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { bar in
                RoundedRectangle(cornerRadius: 1)
                    .fill(bar <= level ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.quaternary))
                    .frame(width: 4, height: CGFloat(4 + bar * 3))
            }
        }
        .frame(width: 24, height: 18, alignment: .bottom)
        .contentShape(.rect)
        .help(rssi.map { String(localized: "訊號 \($0) dBm") } ?? description)
        .accessibilityElement()
        .accessibilityLabel(description)
    }
}
