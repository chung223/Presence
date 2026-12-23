import PresenceCore
import PresenceLink
import SwiftUI

extension UnlockTrace {
    /// 這次解鎖的一段，例如「等手錶 2.1 秒」。
    struct Part: Identifiable, Equatable {
        enum Kind: String {
            case display, watch, phone, prepare, retry, typing, system
        }

        let kind: Kind
        let milliseconds: Int
        var id: Kind { kind }
    }

    /// 比這個短的不列：看不出來，寫出來也是「0.0 秒」。
    private static let shortest = 100
    /// 不等手錶時，最晚到這裡就開始打字；更晚的都是在等手錶（見 WatchUnlockWait）。
    private static let latestWithoutWatch = Int((WatchUnlockWait.minimumWait + WatchUnlockWait.settleDelay(displayAwakeFor: nil)) * 1000)

    /// 從判定你回來到解開，時間花在哪裡，照先後排好。只有真的自動解開的才有。
    ///
    /// 等手錶和等 iPhone 是同時進行的，相加會比實際久。所以只算「當時在等誰」：
    /// iPhone 比手錶早回應，那段時間就全算在等手錶。
    var parts: [Part] {
        guard outcome == .unlocked || outcome == .unlockedBySystem, let end = milliseconds(.unlocked) else { return [] }
        var parts: [Part] = []
        var cursor = 0
        func take(_ kind: Part.Kind, until time: Int?) {
            guard let time, time - cursor >= Self.shortest else { return }
            parts.append(Part(kind: kind, milliseconds: time - cursor))
            cursor = time
        }

        take(.display, until: milliseconds(.displayOn))
        guard let typing = milliseconds(.typingStarted) else {
            // 沒打字就解開了：是 Apple Watch 或 Touch ID
            take(milliseconds(.watchStarted) == nil ? .system : .watch, until: end)
            return parts
        }
        if (attempts ?? 1) > 1 {
            // 前一次的經過沒有留下來，分不出各花多久
            take(.retry, until: typing)
        } else {
            take(.watch, until: milliseconds(.watchEnded))
            take(.phone, until: milliseconds(.phoneAnswered))
            let waitedForWatch = milliseconds(.watchStarted) == nil && typing - cursor > 1000 && typing > Self.latestWithoutWatch
            take(waitedForWatch ? .watch : .prepare, until: typing)
        }
        take(.typing, until: end)
        return parts
    }
}

extension UnlockTrace.Part {
    var title: String {
        switch kind {
        case .display: String(localized: "螢幕亮")
        case .watch: String(localized: "等手錶")
        case .phone: String(localized: "等 iPhone")
        case .prepare: String(localized: "準備")
        case .retry: String(localized: "再試一次")
        case .typing: String(localized: "打字")
        case .system: String(localized: "手錶或 Touch ID")
        }
    }

    var symbol: String {
        switch kind {
        case .display: "display"
        case .watch: "applewatch"
        case .phone: "iphone"
        case .prepare: "ellipsis"
        case .retry: "arrow.clockwise"
        case .typing: "keyboard"
        case .system: "touchid"
        }
    }

    var time: String { Self.time(milliseconds) }

    static func time(_ milliseconds: Int) -> String {
        String(localized: "\((Double(milliseconds) / 1000).formatted(.number.precision(.fractionLength(1)))) 秒")
    }
}

/// 這次解鎖花了多久：一條長條，照時間長短分段。最久的一段用全色，一眼看出慢在哪裡。
struct UnlockTimeline: View {
    let parts: [UnlockTrace.Part]
    @Environment(\.colorScheme) private var colorScheme

    /// 再短也要放得下圖示。
    private static let minimumWidth: CGFloat = 26
    private static let gap: CGFloat = 2
    private static let height: CGFloat = 22

    var body: some View {
        let longest = parts.max { $0.milliseconds < $1.milliseconds }?.kind
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                HStack(spacing: Self.gap) {
                    ForEach(Array(zip(parts, widths(in: proxy.size.width))), id: \.0.id) { part, width in
                        let isLongest = part.kind == longest
                        Image(systemName: part.symbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isLongest ? (colorScheme == .dark ? Color.black : .white) : Palette.accent)
                            .frame(width: width, height: Self.height)
                            .background(Palette.accent.opacity(isLongest ? 1 : 0.22), in: .rect(cornerRadius: 5))
                            .help(Text(verbatim: "\(part.title) \(part.time)"))
                    }
                }
            }
            .frame(height: Self.height)
            .accessibilityHidden(true)

            FlowRow(spacing: 14, lineSpacing: 4) {
                ForEach(parts) { part in
                    HStack(spacing: 4) {
                        Image(systemName: part.symbol).frame(width: 16).accessibilityHidden(true)
                        Text(part.title)
                        Text(part.time)
                            .monospacedDigit()
                            .foregroundStyle(part.kind == longest ? .primary : .secondary)
                            .fontWeight(part.kind == longest ? .semibold : .regular)
                    }
                    .fixedSize()
                    .accessibilityElement(children: .combine)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    /// 照時間分配寬度；太短的先給最小寬度，剩下的再照比例分給其他段。
    private func widths(in total: CGFloat) -> [CGFloat] {
        let available = max(0, total - Self.gap * CGFloat(parts.count - 1))
        var short: Set<UnlockTrace.Part.Kind> = []
        while true {
            let long = parts.filter { !short.contains($0.kind) }
            let sum = CGFloat(long.reduce(0) { $0 + $1.milliseconds })
            let rest = max(0, available - CGFloat(short.count) * Self.minimumWidth)
            func width(_ part: UnlockTrace.Part) -> CGFloat { sum > 0 ? rest * CGFloat(part.milliseconds) / sum : 0 }
            let tooShort = long.filter { width($0) < Self.minimumWidth }
            if tooShort.isEmpty || tooShort.count == long.count {
                return parts.map { short.contains($0.kind) ? Self.minimumWidth : width($0) }
            }
            short.formUnion(tooShort.map(\.kind))
        }
    }
}

/// 一個接一個排，放不下就換到下一行；每一項都不會被拆開。
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let positions = place(subviews, width: proposal.width ?? .infinity)
        return positions.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, point) in zip(subviews, place(subviews, width: bounds.width).points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return (points, CGSize(width: widest, height: y + lineHeight))
    }
}
