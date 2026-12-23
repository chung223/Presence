import AppIntents
import PresenceLink
import SwiftUI
import WidgetKit

@main
struct RemoteWidgets: WidgetBundle {
    var body: some Widget {
        MacStatusWidget()
        LockMacControl()
        PausePresenceControl()
        PresenterLiveActivity()
    }
}

// MARK: - 狀態小工具

struct MacStatusEntry: TimelineEntry {
    let date: Date
    let shared: SharedStatus?
}

struct MacStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> MacStatusEntry {
        MacStatusEntry(date: Date(), shared: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (MacStatusEntry) -> Void) {
        completion(MacStatusEntry(date: Date(), shared: context.isPreview ? .preview : SharedStatusStore.load()))
    }

    /// App 在狀態改變時會請系統重畫。暫停到點、狀態變舊這兩件事時間到了就會發生，一次把那幾格都交出去，不必等 App 被叫醒。
    func getTimeline(in context: Context, completion: @escaping (Timeline<MacStatusEntry>) -> Void) {
        let now = Date()
        let entries = SharedStatusStore.load()?.timeline(from: now).map { MacStatusEntry(date: $0.date, shared: $0.shared) }
        completion(Timeline(entries: entries ?? [MacStatusEntry(date: now, shared: nil)],
                            policy: .after(now.addingTimeInterval(SharedStatus.timelineReload))))
    }
}

struct MacStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.chung.presence.remote.status", provider: MacStatusProvider()) { entry in
            MacStatusView(entry: entry)
                .containerBackground(Palette.card, for: .widget)
        }
        .configurationDisplayName("Mac 狀態")
        .description("看 Presence 目前的狀態，一鍵鎖定 Mac。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct MacStatusView: View {
    let entry: MacStatusEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let shared = entry.shared, shared.isPaired {
            let facts = StatusFacts(shared: shared, date: entry.date)
            switch family {
            case .accessoryCircular: CircularStatus(facts: facts)
            case .accessoryRectangular: RectangularStatus(facts: facts)
            case .accessoryInline: Label(facts.locked ? String(localized: "Mac 已鎖定") : facts.headline, systemImage: facts.symbol)
            case .systemMedium: MediumStatus(facts: facts)
            default: SmallStatus(facts: facts)
            }
        } else {
            VStack(spacing: 4) {
                Image(systemName: "laptopcomputer.slash")
                if family != .accessoryCircular {
                    Text("請先打開 App 配對 Mac").font(.caption).multilineTextAlignment(.center)
                }
            }
        }
    }
}

/// 小工具要顯示的幾件事，每種尺寸共用。圖示與說法跟主畫面一樣。
struct StatusFacts {
    let symbol: String
    let tint: Color
    let headline: String
    let sentence: String
    /// 時間只在需要時寫（鎖定、暫停、舊的狀態），而且是固定時刻：「7 分鐘前」一直在跳，會把視線拉過去。
    let note: String
    let locked: Bool
    /// 暫停到什麼時候。
    let pausedUntil: Date?

    init(shared: SharedStatus, date: Date) {
        let macName = shared.macName ?? "Mac"
        note = shared.timeNote(at: date) ?? macName
        guard let status = shared.status else {
            symbol = "antenna.radiowaves.left.and.right.slash"
            tint = .secondary
            headline = String(localized: "還沒連上 Mac")
            sentence = headline
            locked = false
            pausedUntil = nil
            return
        }
        locked = status.locked
        symbol = locked ? "lock.fill" : status.presence.symbol
        // 舊的狀態不上色，才不會被當成現在的
        tint = shared.isStale(at: date) ? .secondary : locked ? Palette.leaving : status.presence.tint
        headline = status.shortHeadline
        sentence = locked ? String(localized: "Mac 已鎖定") : status.presence == .paused ? status.shortHeadline : status.displayHeadline
        pausedUntil = shared.isPaused(at: date) ? status.pausedUntil : nil
    }
}

// MARK: 主畫面

struct SmallStatus: View {
    let facts: StatusFacts

    var body: some View {
        // 小號在小手機上只剩 116 點高，圓放不下就縮
        ViewThatFits(in: .vertical) {
            content(circle: 44)
            content(circle: 36)
            content(circle: 28)
        }
    }

    private func content(circle: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            StatusSummary(facts: facts, circle: circle, title: facts.headline)
            Spacer(minLength: 8)
            LockButton(locked: facts.locked, height: 32)
        }
    }
}

struct MediumStatus: View {
    let facts: StatusFacts

    var body: some View {
        HStack(spacing: 16) {
            StatusSummary(facts: facts, circle: 48, title: facts.sentence, fill: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(spacing: 10) {
                LockButton(locked: facts.locked)
                if facts.pausedUntil != nil {
                    Button(intent: ResumeMacIntent()) { ActionLabel("恢復", symbol: "play.fill") }
                } else {
                    Button(intent: PauseMacIntent(minutes: 60)) { ActionLabel("暫停 1 小時", symbol: "pause.fill") }
                }
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
        }
    }
}

/// 狀態圓、一句話、一行小字。按下鎖定或暫停，這一塊先變淡，等 App 把新的狀態寫好再亮起來。
private struct StatusSummary: View {
    let facts: StatusFacts
    let circle: CGFloat
    let title: String
    /// 圓在最上面、字在最下面，把高度用滿。
    var fill = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Image(systemName: facts.symbol)
                .font(.system(size: circle * 0.44, weight: .medium))
                .tintedCircle(facts.tint, diameter: circle)
                .widgetAccentable()
                .accessibilityHidden(true)
                .padding(.bottom, 6)
            if fill { Spacer(minLength: 0) }
            // 德文這類長的、或裝置名稱很長時寫成兩行
            WordText(title)
                .font(.headline)
                .minimumScaleFactor(0.7)
            Text(facts.note)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .invalidatableContent()
        .accessibilityElement(children: .combine)
    }
}

/// 鎖好了就退成打勾；還是可以再按一次。
private struct LockButton: View {
    let locked: Bool
    /// 不給就把高度用滿。
    var height: CGFloat?

    var body: some View {
        Button(intent: LockMacIntent()) {
            if locked {
                ActionLabel("已鎖定", symbol: "checkmark", height: height, tint: Palette.leaving)
            } else {
                ActionLabel("鎖定", symbol: "lock.fill", height: height, filled: true)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct ActionLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    var height: CGFloat?
    var tint = Color.primary
    /// 陶土色底、白字。整個畫面只有「鎖定」用。
    var filled = false
    @Environment(\.widgetRenderingMode) private var mode

    init(_ title: LocalizedStringKey, symbol: String, height: CGFloat? = nil, tint: Color = .primary, filled: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.height = height
        self.tint = tint
        self.filled = filled
    }

    var body: some View {
        // 主畫面圖示設成單色或透明時，系統把不透明的地方全塗成同一色：底再用實心的，字就看不見了
        let solid = filled && mode == .fullColor
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small)
            Text(title).lineLimit(height == nil ? 2 : 1).minimumScaleFactor(0.7)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(solid ? .white : tint)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height ?? .infinity)
        .background {
            let shape = RoundedRectangle(cornerRadius: height == nil ? 18 : 16, style: .continuous)
            if solid { shape.fill(Palette.clayGradient) } else { shape.fill(.primary.opacity(0.08)) }
        }
        .contentShape(.rect)
    }
}

// MARK: 鎖定畫面

/// 暫停中畫一圈剩多少時間，其他時候只有圖示。
struct CircularStatus: View {
    let facts: StatusFacts

    var body: some View {
        if let until = facts.pausedUntil {
            // 不知道當初按了多久，以最常用的一小時當一整圈
            ProgressView(timerInterval: until.addingTimeInterval(-3600)...until, countsDown: true) {
                EmptyView()
            } currentValueLabel: {
                Image(systemName: "pause.fill")
            }
            .progressViewStyle(.circular)
            .widgetAccentable()
            .accessibilityLabel(facts.note)
        } else {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: facts.symbol).font(.title2)
            }
            .widgetAccentable()
            .accessibilityElement()
            .accessibilityLabel(facts.sentence)
        }
    }
}

struct RectangularStatus: View {
    let facts: StatusFacts

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: facts.symbol)
                .font(.title2)
                .frame(width: 32)
                .widgetAccentable()
            VStack(alignment: .leading, spacing: 1) {
                Text(facts.headline).font(.headline).widgetAccentable()
                Text(facts.note).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

extension SharedStatus {
    static let preview = SharedStatus(
        macName: "MacBook Pro",
        status: LinkStatus(macName: "MacBook Pro", presence: .near, summary: "iPhone 在附近 · -52 dBm",
                           detail: StatusDetail(kind: .near, devices: ["iPhone"], rssi: -52), locked: false),
        connected: true
    )
}

// MARK: - 控制中心

/// 控制中心、鎖定畫面和動作按鈕都可以放。
struct LockMacControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.chung.presence.remote.lock") {
            ControlWidgetButton(action: LockMacIntent()) {
                Label("鎖定 Mac", systemImage: "lock.laptopcomputer")
            }
            .tint(Palette.clay)
        }
        .displayName("鎖定 Mac")
        .description("用 Presence 立即鎖定配對的 Mac。")
    }
}

struct PausePresenceControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.chung.presence.remote.pause", provider: PausedValueProvider()) { until in
            ControlWidgetToggle("暫停 1 小時", isOn: until != nil, action: SetPresencePausedIntent()) { isOn in
                if isOn {
                    // 剛按下、App 還沒寫好之前還不知道到幾點
                    Label(until.map { String(localized: "暫停到 \(StatusClock.text($0))") } ?? String(localized: "已暫停"),
                          systemImage: "pause.circle.fill")
                } else {
                    Label("自動鎖定中", systemImage: "lock.shield")
                }
            }
            .tint(Palette.paused)
        }
        .displayName("暫停 1 小時")
        .description("打開後一小時內，Mac 不會自動鎖定也不會自動解鎖。")
    }
}

/// 暫停到什麼時候；沒有暫停是 nil。
struct PausedValueProvider: ControlValueProvider {
    var previewValue: Date? { nil }

    func currentValue() async throws -> Date? {
        guard let shared = SharedStatusStore.load(), shared.isPaused() else { return nil }
        return shared.status?.pausedUntil
    }
}
