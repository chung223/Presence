import PresenceLink
import SwiftUI

/// 狀態卡上的內容：一個圖示、一句話、一行小字，最多再一顆按鈕。
/// 跟模型分開，只有確定是「現在的樣子」時才用狀態的顏色，連不上就不會還是綠色的「在附近」。
struct StatusContent: Equatable {
    var symbol: String
    var tint: Color
    var title: String
    /// 不是現在的樣子：標題也用灰色。
    var dimmed = false
    var detail: String?
    /// 第二行是沒做成的原因。
    var isError = false
    /// 連不上時最下面那行：上次確定的樣子。人已經走遠、想知道 Mac 鎖了沒，看的就是這行。
    var note: String?
    var action: ConnectionHint.Action?
    /// 電量、在座、上次鎖定；只有現在的才顯示。
    var mac: MacInfo?
    var locked = false

    init(shown: SharedStatus.Shown, freshness: StatusFreshness, hint: ConnectionHint?, connection: LinkCentral.State,
         error: String?, now: Date = Date()) {
        let lastKnown: String? = if case .lastKnown(let at) = freshness { shown.status?.lastKnownText(at: at, now: now) } else { nil }
        isError = error != nil
        if let hint {
            symbol = hint.symbol
            tint = hint.tint
            title = hint.title
            detail = error ?? hint.detail
            note = lastKnown
            action = hint.action
        } else if freshness == .live, let status = shown.status {
            locked = status.locked
            symbol = locked ? "lock.fill" : status.presence.symbol
            tint = locked ? Palette.leaving : status.presence.tint
            // 暫停的是 Mac，不是哪個裝置：不寫「Apple Watch：已暫停」
            title = locked ? String(localized: "Mac 已鎖定") : status.presence == .paused ? status.shortHeadline : status.displayHeadline
            // 簡報中的暫停到點是保險用的上限，不是使用者選的時間，不寫
            let until = status.presenter == .presenting ? nil : status.pausedUntil.flatMap { $0 > now ? $0 : nil }
            detail = error ?? until.map { String(localized: "暫停到 \(StatusClock.text($0, now: now))") } ?? (locked ? status.displayHeadline : nil)
            mac = status.mac.flatMap { $0.isEmpty ? nil : $0 }
        } else {
            symbol = "antenna.radiowaves.left.and.right.slash"
            tint = .secondary
            title = String(localized: "還沒連上 Mac")
            dimmed = true
            detail = error ?? lastKnown ?? connection.title
            note = error == nil ? nil : lastKnown
        }
    }
}

/// 主畫面最上面的狀態卡。`footer` 是卡片最下面那一列（暫停），沒有就不畫線。
struct StatusCard<Footer: View>: View {
    let content: StatusContent
    /// 狀態放大、置中，把卡片的高度用滿；不是的話排成一列。
    var hero = false
    let act: (ConnectionHint.Action) -> Void
    @ViewBuilder var footer: Footer
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 0) {
            // 上層給多高就用多高，多的留白在狀態這一塊
            status
                .frame(maxHeight: .infinity)
            // 新版 Mac 才會送
            if let mac = content.mac {
                MacInfoRow(mac: mac, locked: content.locked)
                    .transition(.opacity)
            }
            if Footer.self != EmptyView.self {
                Divider().padding(.horizontal, 16)
                footer
            }
        }
        .background(Palette.card, in: .rect(cornerRadius: 26, style: .continuous))
        .cardBorder(cornerRadius: 26)
        .animation(Motion.state, value: content)
    }

    private var status: some View {
        // 平常一橫列；放大時直排置中；輔助字級時字太大，圖示放上面，字才有整列的寬度
        let layout = hero ? AnyLayout(VStackLayout(spacing: 16))
            : typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            Image(systemName: content.symbol)
                .font(.system(size: hero ? 44 : 24, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .tintedCircle(content.tint, diameter: hero ? 104 : 56)
                .accessibilityHidden(true)
            VStack(alignment: hero ? .center : .leading, spacing: hero ? 6 : 3) {
                WordText(content.title)
                    .font(hero ? .title2.weight(.semibold) : .headline)
                    .foregroundStyle(content.dimmed ? .secondary : .primary)
                if let detail = content.detail {
                    WordText(detail)
                        .font(.subheadline)
                        .foregroundStyle(content.isError ? Palette.error : .secondary)
                        .transition(.opacity)
                }
                if let note = content.note {
                    WordText(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
                if let action = content.action {
                    Button(action.title) { act(action) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(hero || typeSize.isAccessibilitySize ? .large : .regular)
                        .fontWeight(.semibold)
                        .tint(Palette.accent)
                        .padding(.top, hero ? 10 : 6)
                        .transition(.opacity)
                }
            }
            .multilineTextAlignment(hero ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            if !hero, !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: hero ? .center : .leading)
    }
}

extension StatusCard where Footer == EmptyView {
    init(content: StatusContent, hero: Bool, act: @escaping (ConnectionHint.Action) -> Void) {
        self.init(content: content, hero: hero, act: act) { EmptyView() }
    }
}

/// 配對的 Mac 的基本資訊：電量、今天在座多久、上次鎖定或解鎖。沒有的項目不顯示（桌機沒有電量）。
/// 圖示一律灰色：這幾項看一眼就好，不要跟上面的狀態搶。只有電量快沒了才用磚紅。
private struct MacInfoRow: View {
    let mac: MacInfo
    let locked: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // 輔助字級時三格並排一定會截字，改成一項一列
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
        layout {
            if let battery = mac.battery {
                item(symbol: batterySymbol(battery), tint: battery <= 20 && mac.charging != true ? Palette.error : .secondary,
                     value: Text(Double(battery) / 100, format: .percent),
                     label: mac.charging == true ? "充電中" : "電量")
            }
            if let seconds = mac.deskSecondsToday {
                item(symbol: "chair",
                     value: Text(Duration.seconds(max(seconds, 0) / 60 * 60),
                                 format: .units(allowed: [.hours, .minutes], width: .narrow)),
                     label: "今天在座")
            }
            // 鎖著就看什麼時候鎖的，沒鎖就看什麼時候解鎖的
            if locked, let at = mac.lastLockedAt {
                item(symbol: "lock.fill", value: Text(Self.clock(at)), label: "上次鎖定")
            } else if let at = mac.lastUnlockedAt ?? mac.lastLockedAt {
                item(symbol: mac.lastUnlockedAt == nil ? "lock.fill" : "lock.open.fill", value: Text(Self.clock(at)),
                     label: mac.lastUnlockedAt == nil ? "上次鎖定" : "上次解鎖")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
        .padding(.bottom, 14)
        .padding(.horizontal, typeSize.isAccessibilitySize ? 16 : 8)
        // numericText 要有動畫交易才會真的滾動數字
        .animation(Motion.state, value: mac)
        .animation(Motion.state, value: locked)
    }

    @ViewBuilder
    private func item(symbol: String, tint: Color = .secondary, value: Text, label: LocalizedStringKey) -> some View {
        if typeSize.isAccessibilitySize {
            // 放不下一列（德文加最大的字）就上下排
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    caption(symbol: symbol, tint: tint, label: label).fixedSize()
                    Spacer(minLength: 8)
                    value.font(.headline).monospacedDigit().fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    caption(symbol: symbol, tint: tint, label: label)
                    value.font(.headline).monospacedDigit()
                }
            }
            .accessibilityElement(children: .combine)
        } else {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(tint)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(height: 22)
                    .accessibilityHidden(true)
                value
                    .font(.headline)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
    }

    private func caption(symbol: String, tint: Color, label: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(label).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    private func batterySymbol(_ level: Int) -> String {
        if mac.charging == true { return "battery.100percent.bolt" }
        switch level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    /// 今天的只寫時間，更早的寫日期。
    private static func clock(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month().day())
    }
}

/// 暫停或恢復自動鎖定與解鎖：一整列，看得出現在的狀態。
struct PauseRow: View {
    /// `footer` 是狀態卡最下面一列，只寫一行；`card` 自己一張卡（iPhone Duo）。
    enum Look { case footer, card }

    let status: LinkStatus?
    var look = Look.footer
    /// 送出中：圖示換成轉圈。
    var busy = false
    let run: (LinkCommand) -> Void

    var body: some View {
        if let until = status?.pausedUntil, until > Date() {
            Button { run(.resume) } label: {
                row(symbol: "play.circle.fill", tint: Palette.near, title: String(localized: "恢復自動鎖定與解鎖"),
                    detail: String(localized: "暫停到 \(StatusClock.text(until))"), trailing: nil)
            }
            .buttonStyle(.plain)
        } else {
            Menu {
                Section("借別人用電腦、開會時") {
                    Button("15 分鐘") { run(.pause(minutes: 15)) }
                    Button("1 小時") { run(.pause(minutes: 60)) }
                    Button("4 小時") { run(.pause(minutes: 240)) }
                }
            } label: {
                row(symbol: "pause.circle.fill", tint: Palette.paused, title: String(localized: "暫停自動鎖定與解鎖"),
                    detail: String(localized: "借別人用電腦、開會時"), trailing: "chevron.up.chevron.down")
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func row(symbol: String, tint: Color, title: String, detail: String, trailing: String?) -> some View {
        let content = HStack(spacing: 12) {
            ZStack {
                if busy {
                    ProgressView().transition(.opacity)
                } else {
                    Image(systemName: symbol)
                        .font(look == .card ? .title2 : .title3)
                        .foregroundStyle(tint)
                        .transition(.opacity)
                }
            }
            .frame(minWidth: 28, minHeight: 28)
            .animation(Motion.state, value: busy)
            VStack(alignment: .leading, spacing: 2) {
                WordText(title).font(.body.weight(look == .card ? .semibold : .medium)).foregroundStyle(.primary)
                if look == .card { WordText(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            if let trailing {
                Image(systemName: trailing).font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        switch look {
        case .footer:
            content
                .padding(.vertical, 8)
                .frame(minHeight: 52)
                .contentShape(.rect)
        case .card:
            content
                .padding(.vertical, 14)
                .background(Palette.card, in: .rect(cornerRadius: 20, style: .continuous))
                .cardBorder(cornerRadius: 20)
                .contentShape(.rect(cornerRadius: 20))
        }
    }
}

/// App 開著時收到的重要提醒（人不在時有人解鎖了 Mac…）：系統這時不跳通知，放在主畫面最上面，看過按叉叉收掉。
struct NoticeCard: View {
    let notice: PhoneNotice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .tintedCircle(Palette.warn, diameter: 36)
                .accessibilityHidden(true)
            WordText(notice.body)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("關閉", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .buttonStyle(.plain)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 10)
        .background(Palette.card, in: .rect(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Palette.warn.opacity(0.35), lineWidth: 1)
        }
    }

    private var symbol: String {
        switch notice.id {
        case .unlockedWhileAway: "lock.open.fill"
        case .lockFailed: "lock.slash.fill"
        case .pausedAway: "figure.walk.departure"
        case .locked: "lock.fill"
        }
    }
}
