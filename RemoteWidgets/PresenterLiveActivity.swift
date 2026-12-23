import ActivityKit
import AppIntents
import PresenceLink
import SwiftUI
import WidgetKit

/// 簡報中的即時動態：鎖定畫面與動態島上的翻頁按鈕。按鈕由 App 執行（LiveActivityIntent），手機鎖著也能按。
/// 外觀跟 App 裡的簡報畫面一致：深色底、陶土色的「下一頁」。淺色模式也是深色，所以顏色都指定用深色那組。
struct PresenterLiveActivity: Widget {
    /// 這兩個給系統的顏色吃不到畫面的深淺色設定，先換算好。
    private static let background = fixedDark(Palette.background).opacity(0.94)
    private static let highlight = fixedDark(Palette.leaving)

    private static func fixedDark(_ color: Color) -> Color {
        Color(uiColor: UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PresenterAttributes.self) { context in
            PresenterLockScreen(macName: context.attributes.macName, talk: Talk(context.state, isStale: context.isStale))
                .activityBackgroundTint(Self.background)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let talk = Talk(context.state, isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    PreviousButton(size: 52, dimmed: !talk.connected).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    NextButton(size: 52, dimmed: !talk.connected).padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        PresentingLabel(talk: talk)
                        TalkClock(talk: talk)
                            .font(.system(size: 26, weight: .semibold, design: .rounded))
                            // 計時的字會把寬度占滿，不設就靠左
                            .multilineTextAlignment(.center)
                    }
                    .environment(\.colorScheme, .dark)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        TalkProgress(talk: talk)
                        EndButton()
                    }
                    .padding(.top, 4)
                    .environment(\.colorScheme, .dark)
                }
            } compactLeading: {
                Image(systemName: "play.rectangle.fill").foregroundStyle(Self.highlight)
            } compactTrailing: {
                TalkClock(talk: talk)
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 52)
                    .environment(\.colorScheme, .dark)
            } minimal: {
                Image(systemName: "play.rectangle.fill").foregroundStyle(Self.highlight)
            }
            .keylineTint(Self.highlight)
        }
    }
}

/// 即時動態要顯示的內容。
struct Talk {
    let startedAt: Date
    /// 設了演講長度才有。
    let endsAt: Date?
    let connected: Bool
    /// 剛才在這裡按的那一下沒翻成功。
    let turnFailed: Bool
    /// 時間到了還在講。系統只在 App 更新、或過了指定時間（`staleDate`）時重畫，所以兩個都看。
    let overtime: Bool

    init(_ state: PresenterAttributes.ContentState, isStale: Bool, now: Date = Date()) {
        startedAt = state.startedAt
        endsAt = state.endsAt.flatMap { $0 > state.startedAt ? $0 : nil }
        connected = state.connected != false
        turnFailed = state.turnFailed == true
        overtime = endsAt.map { isStale || now >= $0 } ?? false
    }
}

struct PresenterLockScreen: View {
    let macName: String
    let talk: Talk

    var body: some View {
        // 系統最多給 160 點高，超過會被切掉
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                PreviousButton(size: 56, dimmed: !talk.connected)
                VStack(spacing: 2) {
                    PresentingLabel(talk: talk)
                    TalkClock(talk: talk)
                        .font(.system(size: 32, weight: .semibold, design: .rounded))
                        .multilineTextAlignment(.center)
                    Text(macName)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                NextButton(size: 68, dimmed: !talk.connected)
            }
            TalkProgress(talk: talk)
            // 自己一排：跟「下一頁」離遠一點，才不會要翻頁卻按到結束
            EndButton()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .environment(\.colorScheme, .dark)
    }
}

/// 平常寫「簡報中」；斷線、沒翻成功、超時的時候換成那件事。
private struct PresentingLabel: View {
    let talk: Talk

    var body: some View {
        Group {
            if !talk.connected {
                Label("連線中", systemImage: "antenna.radiowaves.left.and.right").foregroundStyle(Palette.warn)
            } else if talk.turnFailed {
                Label("沒翻成功", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Palette.warn)
            } else if talk.overtime {
                Label("超時", systemImage: "clock.badge.exclamationmark").foregroundStyle(Palette.error)
            } else {
                Label("簡報中", systemImage: "play.rectangle.fill").foregroundStyle(Palette.leaving)
            }
        }
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

/// 設了演講長度就倒數剩下的時間，到點改成往上數超過多久；沒設就顯示講了多久。系統自己每秒更新。
private struct TalkClock: View {
    let talk: Talk

    var body: some View {
        Group {
            if let endsAt = talk.endsAt, talk.overtime {
                Text(timerInterval: endsAt...Date.distantFuture, countsDown: false).foregroundStyle(Palette.error)
            } else if let endsAt = talk.endsAt {
                Text(timerInterval: talk.startedAt...endsAt, countsDown: true).foregroundStyle(.white)
            } else {
                Text(timerInterval: talk.startedAt...Date.distantFuture, countsDown: false).foregroundStyle(.white)
            }
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

/// 設了演講長度時，計時下面一條細線：不用讀數字也看得出過了多少。
private struct TalkProgress: View {
    let talk: Talk

    var body: some View {
        if let endsAt = talk.endsAt {
            ProgressView(timerInterval: talk.startedAt...endsAt, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
            .tint(talk.overtime ? Palette.error : Palette.clay)
            .frame(height: 4)
            .accessibilityHidden(true)
        }
    }
}

private struct NextButton: View {
    let size: CGFloat
    /// 斷線時變淡，但還是可以按：連回來會照做。
    let dimmed: Bool

    var body: some View {
        Button(intent: NextSlideIntent()) {
            Image(systemName: "chevron.forward")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Palette.stageGradient))
                .opacity(dimmed ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("下一頁")
    }
}

private struct PreviousButton: View {
    let size: CGFloat
    let dimmed: Bool

    var body: some View {
        Button(intent: PreviousSlideIntent()) {
            Image(systemName: "chevron.backward")
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(.white.opacity(0.14)))
                .opacity(dimmed ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("上一頁")
    }
}

private struct EndButton: View {
    var body: some View {
        Button(intent: EndPresentationIntent()) {
            Text("結束簡報")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .frame(minHeight: 32)
                .background(Capsule().fill(.white.opacity(0.14)))
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }
}
