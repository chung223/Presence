import PresenceLink
import SwiftUI
import WidgetKit

/// 錶面複雜功能與 Smart Stack：顯示手錶 App 從 iPhone 拿到的最新狀態，點一下打開 App。
@main
struct WatchWidgets: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.chung.presence.remote.watch.status", provider: WatchStatusProvider()) { entry in
            WatchStatusView(entry: entry)
                .containerBackground(Palette.card, for: .widget)
        }
        .configurationDisplayName("Mac 狀態")
        .description("Presence 目前的狀態。")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}

struct WatchStatusEntry: TimelineEntry {
    let date: Date
    let shared: SharedStatus?
}

struct WatchStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchStatusEntry {
        WatchStatusEntry(date: Date(), shared: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchStatusEntry) -> Void) {
        completion(WatchStatusEntry(date: Date(), shared: SharedStatusStore.load()))
    }

    /// 一次給好幾格：現在、暫停到點、太久沒更新。到了時間自己換，不用等 App 重畫（重畫次數有限額）。
    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchStatusEntry>) -> Void) {
        let now = Date()
        let entries = SharedStatusStore.load()?.timeline(from: now).map { WatchStatusEntry(date: $0.date, shared: $0.shared) }
        completion(Timeline(entries: entries ?? [WatchStatusEntry(date: now, shared: nil)],
                            policy: .after(now.addingTimeInterval(SharedStatus.timelineReload))))
    }
}

struct WatchStatusView: View {
    let entry: WatchStatusEntry
    @Environment(\.widgetFamily) private var family

    private var status: LinkStatus? { entry.shared?.status }
    /// 太久沒更新：變淡、寫上時刻，不要當成現在的樣子。
    private var isStale: Bool { entry.shared?.isStale(at: entry.date) ?? true }
    private var symbol: String {
        guard entry.shared?.isPaired == true else { return "laptopcomputer.slash" }
        guard let status else { return MacPresence.waiting.symbol }
        return status.locked ? "lock.fill" : status.presence.symbol
    }
    private var tint: Color {
        guard let status, !isStale else { return .secondary }
        return status.locked ? Palette.leaving : status.presence.tint
    }
    private var text: String {
        // 錶面角落、單行放不下長句，維持短的「尚未配對」
        guard entry.shared?.isPaired == true else {
            return family == .accessoryRectangular ? String(localized: "請先在 iPhone 配對 Mac") : String(localized: "尚未配對")
        }
        return status?.shortHeadline ?? String(localized: "還沒連上 Mac")
    }
    private var timeNote: String? { entry.shared?.timeNote(at: entry.date) }
    /// 只有一行字的地方：舊的狀態寫「10:41 時的狀態」，是什麼狀態看圖示。
    private var line: String { status != nil && isStale ? timeNote ?? text : text }

    var body: some View {
        switch family {
        case .accessoryRectangular:
            // 小的錶放不下三行時，時刻比 Mac 的名稱重要
            ViewThatFits(in: .vertical) {
                lines([entry.shared?.macName, timeNote])
                lines([timeNote ?? entry.shared?.macName])
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .accessoryInline:
            Label(line, systemImage: symbol)
        case .accessoryCorner:
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(tint)
                .widgetAccentable()
                .widgetLabel(line)
        default:
            circular
                .widgetAccentable()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line)
        }
    }

    private func lines(_ small: [String?]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label {
                Text(text).foregroundStyle(isStale ? .secondary : .primary)
            } icon: {
                Image(systemName: symbol).foregroundStyle(tint)
            }
            .font(.headline)
            .widgetAccentable()
            ForEach(small.compactMap(\.self), id: \.self) { line in
                Text(line).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    /// 圓形只放圖示；暫停中外面多一圈倒數，由系統自己走，不用重畫。
    @ViewBuilder private var circular: some View {
        if let shared = entry.shared, let until = shared.status?.pausedUntil, shared.isPaused(at: entry.date), !isStale {
            ProgressView(timerInterval: min(shared.updatedAt, entry.date)...until, countsDown: true) {
                EmptyView()
            } currentValueLabel: {
                Image(systemName: "pause.fill")
            }
            .progressViewStyle(.circular)
            .tint(tint)
        } else {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: symbol).font(.title3).foregroundStyle(tint)
            }
        }
    }
}
