import PresenceLink
import SwiftUI

/// 主畫面要顯示的東西。跟模型分開，畫面只看這一份，每種狀態都可以直接給值來看。
struct WatchHome: Equatable {
    /// `connected` 是 false 表示還沒確認過，是上次的狀態。
    var shared: SharedStatus
    var lock = LockCardState()
    /// 送出中的暫停或恢復：那一顆轉圈。
    var sending: LinkCommand?
    var failure: WatchFailure?
    var showsProBadge = false

    enum Action {
        case lock, present
        case send(LinkCommand)
    }

    /// 上次的狀態不能當真：Mac 可能早就解鎖了。
    var showsLocked: Bool { shared.connected && lock.isLocked }

    var isPaused: Bool { shared.isPaused() }
}

/// 沒做成的原因。手錶放不下長句：一句發生了什麼，一句怎麼辦。
struct WatchFailure: Equatable {
    var title: String
    var detail: String?

    init(title: String, detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    init(_ failure: LinkCentral.Failure, problem: LinkProblem?) {
        // 跟 iPhone 用同一套說法。藍牙關著時不說「從控制中心打開」：手錶的控制中心沒有藍牙
        let hint: ConnectionHint? = switch failure {
        case .timeout: .make(state: .searching, problem: problem, lostFor: ConnectionHint.delay)
        case .notPaired where problem == .unpairedByMac: .make(state: .searching, problem: problem, lostFor: nil)
        case .unauthorized: .make(state: .unauthorized, problem: nil, lostFor: nil)
        case .notPaired, .bluetoothUnavailable, .rejected: nil
        }
        self.init(title: hint?.title ?? failure.message, detail: hint?.detail)
    }

    /// 按了「鎖定」卻沒鎖上。人可能已經走開了，第一句就要說沒有鎖。
    init(lock failure: LockCardState.Failure, reason: WatchFailure?) {
        switch failure {
        case .notSent(let message): self.init(title: String(localized: "沒有鎖定"), detail: reason?.title ?? message)
        case .notLocked, .unsure: self.init(title: failure.message)
        }
    }
}

/// 手錶主畫面：最上面一眼看到 Mac 的狀態，下面是按鈕。結果與錯誤都出現在第一屏，不用捲動。
struct WatchHomeView: View {
    let home: WatchHome
    let act: (WatchHome.Action) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                WatchStatusRow(home: home)

                // 跟 iPhone 主畫面一樣，兩個主要動作並排
                HStack(spacing: 6) {
                    Button { act(.lock) } label: {
                        WatchTile(title: home.showsLocked ? "已鎖定" : "鎖定", symbol: home.showsLocked ? "checkmark" : "lock.fill",
                                  look: home.showsLocked ? .done : .main, busy: home.lock.isBusy)
                    }
                    Button { act(.present) } label: {
                        WatchTile(title: "簡報", symbol: "play.rectangle.fill", look: .plain, badge: home.showsProBadge ? "PRO" : nil)
                    }
                }
                // 大的錶把多出來的高度給這兩顆，小的錶也留 70 點；104 是狀態列、暫停那排與間距
                .containerRelativeFrame(.vertical) { height, _ in min(max(70, height - 104), 90) }

                HStack(spacing: 6) {
                    if home.isPaused {
                        Button { act(.send(.resume)) } label: {
                            WatchStrip(symbol: "play.fill", title: String(localized: "恢復"), busy: home.sending == .resume)
                        }
                    } else {
                        pauseButton(minutes: 15)
                        pauseButton(minutes: 60)
                    }
                }
            }
            .buttonStyle(WatchPressStyle())
            .animation(Motion.state, value: home)
        }
    }

    private func pauseButton(minutes: Int) -> some View {
        let length = Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return Button { act(.send(.pause(minutes: minutes))) } label: {
            WatchStrip(symbol: "pause.fill", caption: String(localized: "暫停"), title: length,
                       busy: home.sending == .pause(minutes: minutes))
        }
        .accessibilityLabel(minutes == 15 ? Text("暫停 15 分鐘") : Text("暫停 1 小時"))
    }
}

/// 最上面那一列：圖示、幾個字的狀態、一行小字。沒做成時整列換成原因。
private struct WatchStatusRow: View {
    let home: WatchHome

    var body: some View {
        let row = content(now: Date())
        HStack(spacing: 8) {
            Image(systemName: row.symbol)
                .font(.system(size: 17, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .tintedCircle(row.tint, diameter: 36)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.title.keepingWords)
                    .font(.headline)
                    .foregroundStyle(row.dimmed ? .secondary : .primary)
                    // 中文兩行一定放得下，寧可縮小也不要多折一行；其他語言的長句才用到第三行
                    .lineLimit(row.title.count > 24 ? 3 : 2)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.opacity)
                if let detail = row.detail {
                    Text(detail.keepingWords)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(row.detailLines)
                        .minimumScaleFactor(0.7)
                        .contentTransition(.opacity)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        // 有沒有第二行都一樣高，下面的按鈕不會上下跳
        .frame(minHeight: 42)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spoken)
    }

    private struct Content {
        var symbol: String
        var tint: Color
        var title: String
        var detail: String?
        /// 時刻一律擠在一行：抬起手腕後舊狀態換成新的，下面的按鈕才不會在手指底下移位。
        var detailLines = 1
        var dimmed = false
        var spoken: String
    }

    private func content(now: Date) -> Content {
        if let failure = home.failure {
            return Content(symbol: "exclamationmark.triangle.fill", tint: Palette.warn, title: failure.title, detail: failure.detail, detailLines: 2,
                           spoken: [failure.title, failure.detail].compactMap(\.self).joined(separator: "\n"))
        }
        // 鎖定正在等什麼（「正在尋找 Mac」），比平常的小字重要
        let waiting = home.lock.isBusy ? home.lock.detail(now: now) : nil
        guard let status = home.shared.status else {
            let title = String(localized: "還沒連上 Mac")
            return Content(symbol: "ellipsis.circle", tint: .secondary, title: title, detail: waiting, dimmed: true, spoken: title)
        }
        let symbol = status.locked ? "lock.fill" : status.presence.symbol
        let title = status.locked ? String(localized: "Mac 已鎖定") : status.shortHeadline
        let detail = waiting ?? home.shared.timeNote(at: now) ?? reason(status)
        if home.shared.isStale(at: now) {
            // 隔天的要連日期一起寫，後面就放不下「時的狀態」了
            let today = Calendar.current.isDate(home.shared.updatedAt, inSameDayAs: now)
            let detail = waiting == nil && !today ? StatusClock.text(home.shared.updatedAt, now: now) : detail
            return Content(symbol: symbol, tint: .secondary, title: title, detail: detail, dimmed: true,
                           spoken: status.lastKnownText(at: home.shared.updatedAt, now: now))
        }
        return Content(symbol: symbol, tint: status.locked ? Palette.leaving : status.presence.tint, title: title, detail: detail,
                       detailLines: status.presence == .suspended ? 2 : 1,
                       spoken: [title, detail].compactMap(\.self).joined(separator: "\n"))
    }

    /// 平常的小字：是哪個裝置，或為什麼暫停。
    private func reason(_ status: LinkStatus) -> String? {
        guard let detail = status.detail, status.presenter != .presenting else { return nil }
        switch status.presence {
        case .suspended: return status.displayHeadline
        case .near, .leaving, .away, .waiting, .lockPending:
            return detail.devices.isEmpty ? nil : ListFormatter.localizedString(byJoining: detail.devices)
        case .paused, .noDevice, .bluetoothOff: return nil
        }
    }
}

/// 主畫面的大按鈕：鎖定是陶土色，鎖好後換成打勾加細框；簡報是深色底（跟 iPhone 一致）。
/// 送出中，圖示的位置換成轉圈，按鈕大小不變。
private struct WatchTile: View {
    enum Look { case main, done, plain }

    let title: LocalizedStringKey
    let symbol: String
    let look: Look
    var busy = false
    var badge: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                WatchGlyph(symbol: symbol, size: 20, busy: busy)
                    .foregroundStyle(glyph)
                Spacer(minLength: 0)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Palette.leaving, in: Capsule())
                }
            }
            Spacer(minLength: 0)
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .contentTransition(.opacity)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 70, maxHeight: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            shape.fill(Palette.card)
            shape.fill(Palette.clayGradient).opacity(look == .main ? 1 : 0)
            shape.strokeBorder(Palette.clay.opacity(0.5), lineWidth: 1).opacity(look == .done ? 1 : 0)
        }
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var glyph: Color {
        switch look {
        case .main: .white
        case .done: Palette.leaving
        case .plain: Palette.accent
        }
    }
}

/// 下面那一排矮一點的按鈕：暫停、恢復。
private struct WatchStrip: View {
    let symbol: String
    var caption: String?
    let title: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 5) {
            WatchGlyph(symbol: symbol, size: 13, busy: busy)
                .foregroundStyle(Palette.paused)
            VStack(alignment: .leading, spacing: 0) {
                if let caption {
                    Text(caption).font(.footnote).foregroundStyle(.secondary)
                }
                Text(title).font(.headline)
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, minHeight: 46)
        .background(Palette.card, in: .rect(cornerRadius: 18, style: .continuous))
        .contentShape(.rect(cornerRadius: 18, style: .continuous))
    }
}

/// 按鈕上的圖示；送出中同一個位置換成轉圈。
private struct WatchGlyph: View {
    let symbol: String
    let size: CGFloat
    let busy: Bool

    var body: some View {
        ZStack {
            if busy {
                ProgressView().controlSize(.mini).tint(.white).transition(.opacity)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.opacity)
            }
        }
        .frame(width: size * 1.3, height: size * 1.2, alignment: .center)
    }
}

/// 按下時縮一點。
struct WatchPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pressScale(configuration.isPressed)
    }
}

extension Text {
    /// 會折行的中文用這個，見 `String.keepingWords`。旁白唸原本的句子，不要被看不見的字元打斷。
    static func keepingWords(_ text: String) -> Text {
        Text(text.keepingWords).accessibilityLabel(Text(text))
    }
}

extension String {
    /// 中文可以在任何兩個字之間換行，「附近」「不確定」會被拆成兩行。只留標點、空格、兩個詞中間可以換行，
    /// 其他地方放看不見的「這裡不能換行」。單獨一個字的詞（在、不、請）跟著後面的詞。
    ///
    /// 只放在中文字之間和標點前面。英文單字裡也放的話，系統反而會把它當成一個一個字母來拆（「Ma／c」），
    /// 標點也會跑到下一行的開頭（2026-12-23 用各種字級與寬度量過）。
    var keepingWords: String {
        let joiner = "\u{2060}"
        func isChinese(_ text: Substring) -> Bool { text.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) } }
        var result = ""
        var index = startIndex
        var endedWithSingle = false
        /// 詞與詞中間的標點、空格；標點不能自己排到下一行。
        func append(between: Substring) {
            if let first = between.first, "，。、：；！？）」』》".contains(first) { result += joiner }
            result += between
        }
        enumerateSubstrings(in: startIndex..<endIndex, options: .byWords) { _, range, _, _ in
            let word = self[range]
            let chinese = isChinese(word)
            if endedWithSingle, chinese, index == range.lowerBound { result += joiner }
            append(between: self[index..<range.lowerBound])
            result += chinese ? word.map(String.init).joined(separator: joiner) : String(word)
            index = range.upperBound
            endedWithSingle = chinese && word.count == 1
        }
        append(between: self[index...])
        return result
    }
}
