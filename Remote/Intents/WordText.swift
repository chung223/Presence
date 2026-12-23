import SwiftUI

/// 會折行的中文用這個：以詞為單位換行，「附近」「鎖定」不會被拆成兩行；要折成兩行時排得差不多長，不會剩一個字在最後。
/// 系統的 `Text` 可以在任何兩個中文字之間換行，放「不換行」字元（U+2060）也擋不住（2026-12-23 實測），只好自己排。
/// 放在這個資料夾是因為小工具也要用（App 與小工具擴充都會編譯這裡）。
struct WordText: View {
    let text: String
    @Environment(\.multilineTextAlignment) private var alignment

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        let pieces = WordPieces.split(text)
        Group {
            if pieces.count > 1 {
                ViewThatFits(in: .horizontal) {
                    // 放得下一行就交給系統排，標點的間距比較漂亮
                    Text(verbatim: text).lineLimit(1)
                    WordFlow(alignment: alignment) {
                        // 量空格與標點用的，不顯示
                        ForEach(WordFlow.probes, id: \.self) { Text(verbatim: $0).hidden() }
                        ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                            Text(verbatim: piece.text).layoutValue(key: GapAfter.self, value: piece.gap)
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: text))
                .accessibilityAddTraits(.isStaticText)
            } else {
                Text(verbatim: text)
            }
        }
        // 換句子時整句淡過去，不要一個詞一個詞各自移動
        .id(text)
        .transition(.opacity)
    }
}

/// 把一句話切成不能再拆的小段。
nonisolated enum WordPieces {
    struct Piece: Equatable {
        var text: String
        var gap = Gap.none
    }

    /// 跟同一行的下一段之間要留的寬度。
    enum Gap {
        case none
        case space
        /// 全形標點在一段的最後時，系統會切掉它右邊的空白；後面還有字就要補回來。
        case punctuation
    }

    /// 只有一段表示不用自己排：英文這類用空格分開的，系統本來就不會拆。
    static func split(_ text: String) -> [Piece] {
        guard text.unicodeScalars.contains(where: isIdeograph) else { return [Piece(text: text)] }
        var words: [Range<String.Index>] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
            // 中文旁邊的空格有時會自己算一個詞
            if word?.contains(where: { !$0.isWhitespace }) == true { words.append(range) }
        }
        var pieces: [Piece] = []
        var start = text.startIndex
        for index in words.indices.dropLast() {
            let word = words[index], next = words[index + 1]
            // 兩個詞中間的標點與空格跟著前面的詞，左括號與左引號跟著後面的
            var end = next.lowerBound
            while end > word.upperBound, opening.contains(text[text.index(before: end)]) { end = text.index(before: end) }
            let between = text[word.upperBound..<next.lowerBound]
            // 後面緊接著另一個詞才算開頭；「通知你」的「你」是跟著前面的
            let leads = leading.contains(text[next]) && index + 2 < words.count && words[index + 2].lowerBound == next.upperBound
            let breaks = if between.isEmpty {
                // 「下午3:16」這種中文接數字的不拆。單獨一個字的詞不要自己落在行尾或行首：
                // 「與、在、請」跟著後面的詞，其他的（觸控「板」、離開「時」）跟著前面的
                [word, next].allSatisfy { text[$0].unicodeScalars.allSatisfy(isIdeograph) }
                    && !leading.contains(text[word]) && (text[next].count > 1 || leads)
                    && text[start..<word.upperBound].count > 1
            } else {
                // 「5 分鐘」的數字跟著單位
                !(text[word].allSatisfy(\.isNumber) && units.contains(text[next])) && between.contains { $0.isWhitespace || closing.contains($0) || opening.contains($0) }
            }
            guard breaks else { continue }
            append(text[start..<end], to: &pieces)
            start = end
        }
        append(text[start...], to: &pieces)
        return pieces
    }

    private static func append(_ part: Substring, to pieces: inout [Piece]) {
        let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pieces.append(Piece(text: trimmed, gap: part.last?.isWhitespace == true ? .space
                            : trimmed.last.map(closing.contains) == true ? .punctuation : .none))
    }

    private static let leading: Set<Substring> = ["與", "和", "或", "及", "在", "不", "沒", "還", "已", "請", "就", "也", "會", "可", "有",
                                                  "用", "從", "到", "把", "讓", "被", "再", "先", "才", "你", "我", "這", "那"]
    private static let units: Set<Substring> = ["秒", "分", "分鐘", "小時", "時", "天", "頁", "次", "台"]
    private static let opening: Set<Character> = ["（", "「", "『", "《", "〈", "【", "(", "["]
    private static let closing: Set<Character> = ["，", "。", "、", "：", "；", "！", "？", "…", "）", "」", "』", "》", "〉", "】"]

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value)
    }
}

nonisolated private struct GapAfter: LayoutValueKey {
    static let defaultValue = WordPieces.Gap.none
}

/// 由左到右排，放不下就換行。前面幾個子畫面（`probes`）只拿來量寬度。
nonisolated private struct WordFlow: Layout {
    static let probes = ["\u{00A0}", "，字", "，", "字"]

    let alignment: TextAlignment

    private struct Line {
        var range: Range<Int>
        var width: CGFloat
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(within: proposal.width ?? .infinity, subviews)
        let height = lines.reduce(0) { $0 + metrics($1, subviews, proposal.width).height }
        return CGSize(width: lines.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // 用量的時候那個寬度，不用 `bounds`：進位的小數差一點點就會多折一行
        let limit = max(proposal.width ?? .infinity, bounds.width)
        for probe in subviews.prefix(Self.probes.count) { probe.place(at: bounds.origin, proposal: .unspecified) }
        let gaps = gaps(subviews)
        var y = bounds.minY
        for line in lines(within: limit, subviews) {
            let (height, baseline) = metrics(line, subviews, limit)
            var x = switch alignment {
            case .leading: bounds.minX
            case .center: bounds.midX - line.width / 2
            case .trailing: bounds.maxX - line.width
            }
            for index in line.range {
                let fit = ProposedViewSize(width: min(limit, bounds.width), height: nil)
                let size = subviews[index].dimensions(in: subviews[index].sizeThatFits(.unspecified).width > limit ? fit : .unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + baseline - size[.firstTextBaseline]),
                                      proposal: ProposedViewSize(width: size.width, height: size.height))
                x += size.width + gaps[index]
            }
            y += height
        }
    }

    private func gaps(_ subviews: Subviews) -> [CGFloat] {
        let probe = subviews.prefix(Self.probes.count).map { $0.sizeThatFits(.unspecified).width }
        let punctuation = max(probe[1] - probe[2] - probe[3], 0)
        return subviews.map {
            switch $0[GapAfter.self] {
            case .none: 0
            case .space: probe[0]
            case .punctuation: punctuation
            }
        }
    }

    /// 先看最少要幾行，再找折成那幾行時最窄的寬度：兩行差不多長，不會剩一個字在最後一行。
    private func lines(within limit: CGFloat, _ subviews: Subviews) -> [Line] {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let gaps = gaps(subviews)
        let greedy = wrap(limit, widths, gaps)
        // 最長的那一段都放不下，就沒有更窄的可以找
        guard greedy.count > 1, limit.isFinite, let widest = widths.dropFirst(Self.probes.count).max(), widest <= limit else { return greedy }
        var low = widest - 1
        var high = limit
        var best = greedy
        while high - low > 2 {
            let middle = (low + high) / 2
            let candidate = wrap(middle, widths, gaps)
            if candidate.count <= greedy.count, middle >= widest {
                best = candidate
                high = middle
            } else {
                low = middle
            }
        }
        return best
    }

    private func wrap(_ limit: CGFloat, _ widths: [CGFloat], _ gaps: [CGFloat]) -> [Line] {
        var lines: [Line] = []
        for index in widths.indices.dropFirst(Self.probes.count) {
            if let last = lines.last {
                let width = last.width + gaps[index - 1] + widths[index]
                if width <= limit {
                    lines[lines.count - 1] = Line(range: last.range.lowerBound..<index + 1, width: width)
                    continue
                }
            }
            lines.append(Line(range: index..<index + 1, width: min(widths[index], limit)))
        }
        return lines
    }

    /// 中文和英文的字型高度不一樣，要對齊基線。
    private func metrics(_ line: Line, _ subviews: Subviews, _ limit: CGFloat?) -> (height: CGFloat, baseline: CGFloat) {
        var above: CGFloat = 0, below: CGFloat = 0
        for index in line.range {
            let wide = limit.map { subviews[index].sizeThatFits(.unspecified).width > $0 } ?? false
            let size = subviews[index].dimensions(in: wide ? ProposedViewSize(width: limit, height: nil) : .unspecified)
            above = max(above, size[.firstTextBaseline])
            below = max(below, size.height - size[.firstTextBaseline])
        }
        return (above + below, above)
    }
}
