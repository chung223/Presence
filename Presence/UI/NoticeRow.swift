import PresenceLink
import SwiftUI

/// 圖示、文字、按鈕排成一列。寬度放不下整句文字時，按鈕移到下一行，中文才不會被硬拆成兩行。
/// 不用 `ViewThatFits`：狀態卡每秒更新，它每次排版都會把沒選上的那一種整個重建。
nonisolated struct AdaptiveRow: Layout {
    var spacing: CGFloat = 12
    var lineSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let plan = plan(proposal.width, subviews)
        return CGSize(width: proposal.width ?? plan.idealWidth, height: plan.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let plan = plan(bounds.width, subviews)
        let textX = bounds.minX + plan.icon.width + spacing
        let middle = bounds.minY + plan.topHeight / 2
        subviews[0].place(at: CGPoint(x: bounds.minX, y: middle), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: textX, y: middle), anchor: .leading,
                          proposal: ProposedViewSize(width: plan.textWidth, height: nil))
        if plan.isStacked {
            subviews[2].place(at: CGPoint(x: textX, y: bounds.minY + plan.topHeight + lineSpacing), anchor: .topLeading,
                              proposal: ProposedViewSize(width: plan.textWidth, height: nil))
        } else {
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: middle), anchor: .trailing, proposal: .unspecified)
        }
    }

    private struct Plan {
        var icon: CGSize
        var textWidth: CGFloat
        var topHeight: CGFloat
        var height: CGFloat
        var isStacked: Bool
        var idealWidth: CGFloat
    }

    private func plan(_ width: CGFloat?, _ subviews: Subviews) -> Plan {
        guard subviews.count == 3 else {
            return Plan(icon: .zero, textWidth: 0, topHeight: 0, height: 0, isStacked: false, idealWidth: 0)
        }
        let icon = subviews[0].sizeThatFits(.unspecified)
        let text = subviews[1].sizeThatFits(.unspecified)
        let actions = subviews[2].sizeThatFits(.unspecified)
        let actionsWidth = actions.width > 0 ? actions.width + spacing : 0
        let idealWidth = icon.width + spacing + text.width + actionsWidth
        guard let width, width < idealWidth else {
            let top = max(icon.height, text.height, actions.height)
            return Plan(icon: icon, textWidth: text.width, topHeight: top, height: top, isStacked: false, idealWidth: idealWidth)
        }
        let textWidth = max(0, width - icon.width - spacing)
        let top = max(icon.height, subviews[1].sizeThatFits(ProposedViewSize(width: textWidth, height: nil)).height)
        // 按鈕區也可能折行（例如搬移失敗的原因），要用真正給它的寬度量，不然會蓋到下面那一列
        let below = actionsWidth > 0 ? lineSpacing + subviews[2].sizeThatFits(ProposedViewSize(width: textWidth, height: nil)).height : 0
        return Plan(icon: icon, textWidth: textWidth, topHeight: top, height: top + below, isStacked: true, idealWidth: idealWidth)
    }
}

/// 狀態卡下面的一列提醒：左邊說發生了什麼，右邊是現在可以做的事。
/// 底色跟其他卡片一樣，只有圖示有顏色：這些都不是緊急的事，不要整塊上色嚇人。
struct NoticeRow<Actions: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    var detail: String?
    @ViewBuilder let actions: Actions

    var body: some View {
        AdaptiveRow {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .tintedCircle(tint, diameter: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) { actions }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .overviewCard()
    }
}

/// 收起一列提醒的小叉叉。
struct CloseButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(title)
    }
}

/// 文字按鈕。系統的連結樣式是鮮藍色，跟其他顏色不搭。
struct TextLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Palette.accent)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(.rect)
            .pointerStyle(.link)
    }
}

extension ButtonStyle where Self == TextLinkStyle {
    static var textLink: TextLinkStyle { TextLinkStyle() }
}

/// 整列都能按的展開：系統的樣式只有最前面那個小箭頭能按，不好點。
struct RowDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            DisclosureHeader(isExpanded: configuration.$isExpanded) { configuration.label }
            if configuration.isExpanded {
                configuration.content.transition(.appear)
            }
        }
    }
}

struct DisclosureHeader<Label: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let label: Label

    var body: some View {
        Button {
            withAnimation(Motion.state) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
                    .accessibilityHidden(true)
                label
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? Text("已展開") : Text("已收起"))
    }
}

extension View {
    /// 總覽每一塊的底。
    func overviewCard() -> some View {
        background(.background.secondary, in: .rect(cornerRadius: 14))
    }
}
