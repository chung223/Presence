import Charts
import PresenceCore
import PresenceLink
import SwiftUI

/// 在座時間：今天坐了多久、最近 7 天的趨勢，以及久坐提醒。
struct DeskTimeView: View {
    @Bindable var model: AppModel

    var body: some View {
        let calendar = Calendar.current
        let now = model.now
        let desk = model.deskTime
        let days = (0..<7).reversed().compactMap { offset -> WeekChart.Day? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: calendar.startOfDay(for: now)) else { return nil }
            return WeekChart.Day(date: date, minutes: Int(desk.total(on: date, calendar: calendar, now: now) / 60))
        }

        Form {
            Section {
                HStack(spacing: 16) {
                    tile("今天在座", desk.total(on: now, calendar: calendar, now: now))
                    Divider()
                    tile("目前這一段", desk.currentDuration(at: now))
                    Divider()
                    tile("今天最長的一段", desk.longestSession(on: now, calendar: calendar, now: now))
                }
                .padding(.vertical, 6)
            }

            Section("最近 7 天") {
                WeekChart(days: days)
                    .equatable()
                    .frame(height: 190)
                    .padding(.vertical, 6)
            }

            Section {
                Toggle("久坐提醒", isOn: reminderBinding)
                if model.preferences.sittingReminderEnabled, model.notificationsDenied {
                    NotificationsOffRow()
                }
                Picker("連續坐多久提醒一次", selection: $model.preferences.sittingReminderInterval) {
                    ForEach(Self.intervals(including: model.preferences.sittingReminderInterval), id: \.self) {
                        Text(AppModel.describe($0)).tag($0)
                    }
                }
                .disabled(!model.preferences.sittingReminderEnabled)
            } footer: {
                Notes(
                    ("clock", "依裝置在附近的時間計算，離開不到 3 分鐘算同一段"),
                    ("internaldrive", "只存在這台 Mac，保留 60 天")
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle("在座時間")
        .animation(Motion.state, value: model.preferences.sittingReminderEnabled && model.notificationsDenied)
    }

    /// 打開時順便請系統允許通知：沒有允許的話，時間到了也不會響。
    private var reminderBinding: Binding<Bool> {
        Binding(get: { model.preferences.sittingReminderEnabled }, set: { enabled in
            model.preferences.sittingReminderEnabled = enabled
            if enabled { Task { await model.requestNotifications() } }
        })
    }

    /// 目前的值不在固定的選項裡也要列出來，否則選單會是空白的。
    private static func intervals(including current: TimeInterval) -> [TimeInterval] {
        Set([30, 45, 60, 90, 120].map { $0 * 60 }).union([current]).sorted()
    }

    private func tile(_ title: LocalizedStringKey, _ duration: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(Self.format(duration))
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .contentTransition(.numericText())
                .animation(Motion.state, value: Self.format(duration))
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// 例如「2 小時 15 分鐘」、「0 分鐘」。
    static func format(_ duration: TimeInterval) -> String {
        (duration < 3600 ? minutesOnly : hoursAndMinutes).string(from: max(0, duration)) ?? ""
    }

    // 總覽、選單與這一頁每秒都要用，建一次就好
    private static let minutesOnly = formatter([.minute])
    private static let hoursAndMinutes = formatter([.hour, .minute])

    private static func formatter(_ units: NSCalendar.Unit) -> DateComponentsFormatter {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = units
        formatter.unitsStyle = .short
        return formatter
    }
}

/// 最近 7 天的長條圖。這一頁每秒都會重算，圖只在分鐘數變了才重畫。
private struct WeekChart: View, Equatable {
    struct Day: Identifiable, Equatable {
        let date: Date
        let minutes: Int
        var id: Date { date }
        var hours: Double { Double(minutes) / 60 }
        var duration: String { DeskTimeView.format(TimeInterval(minutes * 60)) }
    }

    let days: [Day]
    /// 滑鼠停在哪一天；沒有的話標今天。
    @State private var hovered: Date?

    static func == (a: WeekChart, b: WeekChart) -> Bool { a.days == b.days }

    var body: some View {
        let today = days.last?.date
        let labelled = hovered ?? today
        // 上面留一點，最高的那天才放得下時間
        let top = max(1, days.map(\.hours).max() ?? 0) * 1.18
        // 用混出來的顏色，不用半透明：半透明的長條後面會看到格線
        let past = Palette.accent.mix(with: Color(nsColor: .windowBackgroundColor), by: 0.55)
        // 字要置中在「到下一個刻度」的中間，所以最後一天後面也要有一個刻度
        let ticks = days.map(\.date) + (today.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: $0) }.map { [$0] } ?? [])
        Chart(days) { day in
            BarMark(
                x: .value("日期", day.date, unit: .day),
                y: .value("小時", day.hours),
                width: .fixed(28)
            )
            .foregroundStyle(day.date == today ? Palette.accent : past)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
            .annotation(position: .top, spacing: 4) {
                if day.date == labelled {
                    Text(day.duration)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .fixedSize()
                }
            }
            .accessibilityLabel(day.date.formatted(.dateTime.weekday(.wide)))
            .accessibilityValue(day.duration)
        }
        .chartXAxis {
            AxisMarks(values: ticks) { value in
                AxisValueLabel(centered: true) {
                    if let date = value.as(Date.self), date <= today ?? date {
                        Text(date, format: .dateTime.weekday(.narrow))
                            .fontWeight(date == today ? .semibold : .regular)
                            .foregroundStyle(Color(nsColor: date == today ? .labelColor : .secondaryLabelColor))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel().font(.caption.monospacedDigit()).foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
        }
        .chartYAxisLabel("小時")
        .chartYScale(domain: 0...top)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(.rect)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): hover(at: point, proxy, geometry)
                        case .ended: hovered = nil
                        }
                    }
            }
        }
    }

    private func hover(at point: CGPoint, _ proxy: ChartProxy, _ geometry: GeometryProxy) {
        guard let plot = proxy.plotFrame.map({ geometry[$0] }), plot.contains(point),
              let date = proxy.value(atX: point.x - plot.minX, as: Date.self) else {
            hovered = nil
            return
        }
        let day = days.last { $0.date <= date }?.date
        if hovered != day { hovered = day }
    }
}
