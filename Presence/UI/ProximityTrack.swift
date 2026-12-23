import PresenceCore
import PresenceLink
import SwiftUI

/// 總覽的距離尺：左邊是這台 Mac，每台裝置照自己的設定放在尺上，看一眼就知道離鎖定還有多遠。
struct ProximityTrack: View {
    let model: AppModel
    /// 訊號每秒都在跳。換段或差很多才移動，否則人沒動、圖示一直晃（見 `ProximityMarker`）。
    @State private var markers: [UUID: ProximityMarker] = [:]

    var body: some View {
        let points = model.preferences.devices.map(point)
        DistanceRuler(points: points, active: active(points), locks: model.locksNow, unlocks: model.unlocksNow)
            .onChange(of: model.now) {
                markers = Dictionary(uniqueKeysWithValues: model.preferences.devices.map { ($0.id, marker(for: $0)) })
            }
    }

    private func marker(for device: MonitoredDevice) -> ProximityMarker {
        var marker = markers[device.id] ?? ProximityMarker()
        let engine = model.group.engine(for: device.id)
        marker.update(rssi: engine?.smoothedRSSI, silentFor: engine?.silence(at: model.now) ?? .infinity,
                      scale: ProximityScale(unlockRSSI: device.unlockRSSI, lockRSSI: device.lockRSSI))
        return marker
    }

    private func point(_ device: MonitoredDevice) -> DistanceRuler.Point {
        // 第一次畫的時候還沒有存過，直接用現在的訊號，不要先全部擠在最右邊再滑過來
        let rssi = (markers[device.id] ?? marker(for: device)).rssi
        return .init(id: device.id.uuidString, name: device.displayName, symbol: DeviceIcon.symbol(for: device.name),
                     rssi: rssi, scale: ProximityScale(unlockRSSI: device.unlockRSSI, lockRSSI: device.lockRSSI))
    }

    /// 決定結果的那一段：任一台在就算在的話看最近的，每一台都要在的話看最遠的。都沒有訊號時不標。
    private func active(_ points: [DistanceRuler.Point]) -> ProximityScale.Zone? {
        let heard = points.filter(\.hasSignal)
        switch model.preferences.devicePolicy {
        case .anyNear: return heard.min { $0.position < $1.position }?.zone
        case .allNear: return heard.count < points.count ? nil : heard.max { $0.position < $1.position }?.zone
        }
    }
}

/// 只負責畫：三段、每段的名稱、尺上的圖示。校準的結果也用它。
struct DistanceRuler: View {
    struct Point: Identifiable, Equatable {
        let id: String
        let name: String
        let symbol: String
        let position: Double
        let zone: ProximityScale.Zone
        let hasSignal: Bool
        let help: String

        init(id: String, name: String, symbol: String, rssi: Int?, scale: ProximityScale) {
            self.id = id
            self.name = name
            self.symbol = symbol
            position = scale.position(of: rssi)
            zone = scale.zone(of: rssi)
            hasSignal = rssi != nil
            help = rssi.map { String(localized: "\(name)：\($0) dBm") } ?? String(localized: "\(name)：沒有訊號")
        }

        /// 旁白念的：「iPhone 在旁邊」。
        var spoken: String {
            guard hasSignal else { return String(localized: "\(name)沒有訊號") }
            return switch zone {
            case .near: String(localized: "\(name)在旁邊")
            case .middle: String(localized: "\(name)在中間")
            case .away: String(localized: "\(name)離開了")
            }
        }
    }

    let points: [Point]
    /// 現在算在哪一段，那一段會加深。
    let active: ProximityScale.Zone?
    /// 走到那一段真的會發生什麼。自動鎖定關著或暫停中，就不要寫「鎖定」。
    var locks = true
    var unlocks = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let iconSize: CGFloat = 34

    var body: some View {
        HStack(alignment: .ruler, spacing: 14) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
                .alignmentGuide(.ruler) { $0[.bottom] - 4 }
            VStack(spacing: 4) {
                MarkerRow(iconSize: Self.iconSize) {
                    ForEach(points) { point in
                        marker(point).layoutValue(key: Position.self, value: point.position)
                    }
                }
                ZoneRow {
                    segment(.near)
                    segment(.middle)
                    segment(.away)
                }
                .alignmentGuide(.ruler) { $0[VerticalAlignment.center] }
                ZoneRow {
                    label(.near)
                    label(.middle)
                    label(.away)
                }
                .padding(.top, 4)
            }
        }
        .animation(reduceMotion ? nil : Motion.state, value: points)
        .animation(Motion.state, value: active)
        // 校準的結果也用這把尺，所以寫在這裡，兩邊都聽得懂
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(points.map(\.spoken).joined(separator: String(localized: "，")))
    }

    private func marker(_ point: Point) -> some View {
        let tint = point.hasSignal ? Self.tint(point.zone) : .secondary
        return VStack(spacing: 4) {
            Text(point.name)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 110)
            Image(systemName: point.symbol)
                .font(.system(size: 17))
                .foregroundStyle(tint)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .background(.background, in: .circle)
                .overlay { Circle().strokeBorder(tint.opacity(0.6), lineWidth: 1.5) }
            Rectangle()
                .fill(tint.opacity(0.6))
                .frame(width: 1.5, height: 5)
        }
        .opacity(point.hasSignal ? 1 : 0.45)
        .help(point.help)
    }

    private func segment(_ zone: ProximityScale.Zone) -> some View {
        Capsule()
            .fill(Self.tint(zone).opacity(zone == active ? 0.65 : 0.22))
            .frame(height: 8)
    }

    private func label(_ zone: ProximityScale.Zone) -> some View {
        Text(Self.title(zone, locks: locks, unlocks: unlocks))
            .font(.callout.weight(zone == active ? .semibold : .regular))
            .foregroundStyle(zone == active ? .primary : .secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
    }

    private static func title(_ zone: ProximityScale.Zone, locks: Bool, unlocks: Bool) -> String {
        switch zone {
        case .near: unlocks ? String(localized: "在旁邊 · 解鎖") : String(localized: "在旁邊")
        case .middle: String(localized: "中間 · 維持現狀")
        case .away: locks ? String(localized: "離開 · 鎖定") : String(localized: "離開")
        }
    }

    private static func tint(_ zone: ProximityScale.Zone) -> Color {
        switch zone {
        case .near: Palette.near
        case .middle: .secondary
        case .away: Palette.leaving
        }
    }
}

// MARK: - 排版

private extension VerticalAlignment {
    /// 尺的中線：左邊的電腦要坐在尺上。
    enum RulerLine: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    static let ruler = VerticalAlignment(RulerLine.self)
}

nonisolated private struct Position: LayoutValueKey {
    static let defaultValue = 0.0
}

/// 三段照 `ProximityScale` 的比例分寬度，尺和下面的字才對得齊。
nonisolated private struct ZoneRow: Layout {
    private static let gap: CGFloat = 3

    private func widths(_ total: CGFloat) -> [CGFloat] {
        [ProximityScale.nearWidth, ProximityScale.middleWidth, ProximityScale.awayWidth].map { max(0, total - 2 * Self.gap) * $0 }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 480
        let height = zip(subviews, widths(width)).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max()
        return CGSize(width: width, height: height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths(bounds.width)) {
            subview.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + Self.gap
        }
    }
}

/// 把圖示放到各自的位置，太近就往兩邊推開，名稱不超出尺的兩端。
nonisolated private struct MarkerRow: Layout {
    let iconSize: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 480, height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let positions = subviews.map { $0[Position.self] }
        let order = Self.order(positions)
        var sorted = order.map { positions[$0] }
        for index in sorted.indices.dropFirst() { sorted[index] = max(sorted[index], sorted[index - 1]) }
        // 名稱比圖示寬，相鄰兩個名稱也不能疊到
        let names = zip(order, order.dropFirst()).map { (widths[$0] + widths[$1]) / 2 + 8 }.max() ?? 0
        let centers = ProximityScale.spread(sorted, width: bounds.width, spacing: max(iconSize + 10, names),
                                            inset: (widths.max() ?? 0) / 2)
        for (index, x) in zip(order, centers) {
            subviews[index].place(at: CGPoint(x: bounds.minX + x, y: bounds.maxY), anchor: .bottom, proposal: .unspecified)
        }
    }

    /// 由近到遠。差一點點的維持原本的前後：手機和手錶都在身上時訊號差不多，不要一直互換位置。
    private static func order(_ positions: [Double]) -> [Int] {
        var order = Array(positions.indices)
        for end in order.indices.dropFirst() {
            var index = end
            while index > 0, positions[order[index]] < positions[order[index - 1]] - 0.1 {
                order.swapAt(index, index - 1)
                index -= 1
            }
        }
        return order
    }
}
