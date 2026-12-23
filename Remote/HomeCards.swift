import PresenceLink
import SwiftUI

/// 主畫面的大按鈕。整個畫面只有「立即鎖定」是陶土色，一眼就知道要按哪裡；
/// 簡報與觸控板是打開另一個深色畫面，所以卡片也是深色的（淺色模式也一樣）。
struct HomeCard: View {
    enum Look {
        /// 立即鎖定。
        case main
        /// 已經鎖好了：卡片退成底色加細框，不再像在催人按。還是可以再按一次。
        case done
        /// 簡報、觸控板。
        case stage
    }

    let title: String
    let detail: String
    let symbol: String
    let look: Look
    var badge: String?
    /// 送出中：圖示換成轉圈。
    var busy = false
    /// 圖示在左、字在右的一橫列。
    var banner = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        content
            .padding(16)
            .background { background }
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .environment(\.colorScheme, look == .stage ? .dark : colorScheme)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        if banner {
            HStack(spacing: 14) {
                glyph
                VStack(alignment: .leading, spacing: 2) { text }
                Spacer(minLength: 4)
                trailing
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .top) {
                    glyph
                    Spacer(minLength: 4)
                    trailing.padding(.top, badge == nil ? 4 : 0)
                }
                Spacer(minLength: 8)
                text
            }
            // 118 加上下留白是 150；高度由上層決定，並排的兩張才會一樣高
            .frame(maxWidth: .infinity, minHeight: 118, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var text: some View {
        Group {
            if banner {
                WordText(title)
            } else {
                // 德文的「簡報遙控」是很長的一個字，寧可小一點也不要切掉
                Text(title).lineLimit(1).minimumScaleFactor(0.5).contentTransition(.opacity)
            }
        }
        .font(.title3.weight(.bold))
        .foregroundStyle(look == .done ? Palette.leaving : .white)
        // 陶土色上的字不加透明度，對比才夠
        WordText(detail)
            .font(.footnote)
            .foregroundStyle(look == .done ? Palette.leaving : .white.opacity(look == .stage ? 0.75 : 1))
            .multilineTextAlignment(.leading)
    }

    private var glyph: some View {
        ZStack {
            if busy {
                ProgressView().tint(.white).transition(.opacity)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(look == .done ? Palette.leaving : .white)
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.opacity)
            }
        }
        .frame(width: 48, height: 48)
        .background {
            switch look {
            case .main: Circle().fill(.white.opacity(0.2))
            case .done: Circle().fill(Palette.leaving.opacity(Palette.glyphOpacity(colorScheme)))
            case .stage: Circle().fill(Palette.stageGradient)
            }
        }
        .animation(Motion.state, value: busy)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var trailing: some View {
        if let badge {
            Text(badge)
                .font(.caption2.weight(.heavy))
                .foregroundStyle(.black)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Palette.stageGradient, in: Capsule())
        } else if look == .stage {
            // 鎖定是按了就做，不是進下一頁，所以不放箭頭
            Image(systemName: "chevron.forward")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white.opacity(0.6))
                .accessibilityHidden(true)
        }
    }

    /// 兩種底疊著換透明度，鎖好的時候是淡過去，不是硬切。
    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if look == .stage {
            ZStack {
                shape.fill(Palette.card)
                shape.fill(.white.opacity(0.07))
            }
            .cardBorder(cornerRadius: 26)
        } else {
            ZStack {
                shape.fill(Palette.card)
                shape.strokeBorder(Palette.clay.opacity(0.35), lineWidth: 1)
                shape.fill(Palette.clayGradient).opacity(look == .main ? 1 : 0)
            }
        }
    }
}

/// 卡片按下時縮一點。
struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.pressScale(configuration.isPressed)
    }
}

extension Palette {
    /// 霧藍的實心按鈕，配白字。`accent` 在深色模式是淺的，白字放上去看不清楚；這組跟 Mac 側邊欄選取的那一列一樣。
    static let filledAccent = Code.macAccent.color
}
