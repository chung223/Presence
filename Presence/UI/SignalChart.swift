import Charts
import PresenceCore
import PresenceLink
import SwiftUI

/// 最近 3 分鐘的訊號，預設收起。平常看距離尺就夠了，這裡給想知道「剛才怎麼會鎖」的人看。
struct SignalChartCard: View {
    let model: AppModel
    @AppStorage("overview.showsSignalChart") private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            SignalChart(model: model)
        } label: {
            Text("訊號圖").font(.headline)
        }
        .disclosureGroupStyle(RowDisclosureStyle())
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overviewCard()
    }
}

/// 每台裝置一條線，上近下遠。用跟距離尺同一把尺：每台的設定不一樣，換算之後「在旁邊」與「離開」的界線才會是同一條。
private struct SignalChart: View {
    let model: AppModel

    /// 這一秒要畫的東西。整張圖重畫一次要十幾毫秒，不能每收到一筆訊號就來一次。
    private struct Snapshot {
        let devices: [MonitoredDevice]
        let samples: [UUID: [AppModel.RSSIPoint]]
        let smoothed: [UUID: [AppModel.RSSIPoint]]
        let end: Date

        init(_ model: AppModel) {
            devices = model.preferences.devices
            samples = model.samples
            smoothed = model.smoothed
            end = model.now
        }
    }

    /// 跟界線的綠、陶土分得開。
    private static let colors = [Palette.accent, Palette.warn, Palette.paused, Palette.error]
    private static let nearLine = 1 - ProximityScale.nearWidth
    private static let awayLine = ProximityScale.awayWidth

    var body: some View {
        PerSecond(model: model, read: Snapshot.init) { chart($0) }
    }

    private func chart(_ data: Snapshot) -> some View {
        let devices = data.devices
        return Chart {
            ForEach(devices) { device in
                let scale = ProximityScale(unlockRSSI: device.unlockRSSI, lockRSSI: device.lockRSSI)
                ForEach(data.samples[device.id] ?? []) { point in
                    PointMark(x: .value("時間", point.date), y: .value("距離", 1 - scale.position(of: point.rssi)))
                        .symbolSize(10)
                        .foregroundStyle(by: .value("裝置", device.displayName))
                        .opacity(0.3)
                }
                ForEach(data.smoothed[device.id] ?? []) { point in
                    LineMark(x: .value("時間", point.date), y: .value("距離", 1 - scale.position(of: point.rssi)),
                             // 兩台同名時不能用名稱分，會連成同一條線
                             series: .value("裝置", device.id.uuidString))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(by: .value("裝置", device.displayName))
                }
            }
            line(Self.nearLine, Palette.near)
            line(Self.awayLine, Palette.leaving)
        }
        .chartForegroundStyleScale(range: Self.colors)
        .chartXScale(domain: data.end.addingTimeInterval(-180)...data.end)
        .chartYScale(domain: 0...1)
        .chartXAxis {
            AxisMarks(values: .stride(by: .minute)) {
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        // 兩段的名稱寫在右邊，不會壓到線。不寫數字：對看的人沒有意義，要看確切的值，滑鼠停在距離尺的圖示上
        .chartYAxis {
            AxisMarks(values: [(1 + Self.nearLine) / 2]) { AxisValueLabel { Text("在旁邊").foregroundStyle(Palette.near) } }
            AxisMarks(values: [Self.awayLine / 2]) { AxisValueLabel { Text("離開").foregroundStyle(Palette.leaving) } }
        }
        .chartLegend(devices.count > 1 ? .visible : .hidden)
        .chartLegend(position: .top, alignment: .leading)
        .chartPlotStyle { $0.clipped() }
        .frame(height: 200)
        .overlay {
            if devices.allSatisfy({ data.samples[$0.id]?.isEmpty ?? true }) {
                Text("還沒有收到訊號").foregroundStyle(.secondary)
            }
        }
    }

    private func line(_ value: Double, _ color: Color) -> some ChartContent {
        RuleMark(y: .value("距離", value))
            .foregroundStyle(color)
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
    }
}
