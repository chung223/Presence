import SwiftUI

/// 整個產品共用的動效：Mac、iPhone、手錶都用這四種，不要在畫面裡另外寫曲線與時長。
///
/// 原則：只有狀態真的改變時動一下，不做一直在動的效果；位移、縮放在「減少動態效果」打開時改成只淡入淡出。
/// 不在這裡的（功能性的，不是裝飾）：螢光筆線淡掉 0.8 秒、離開倒數的那一圈 linear 1 秒、雷射筆跟手 0.07 秒。
public enum Motion {
    /// 按下的回饋（縮到 `pressScale`）。
    public static let press = Animation.spring(duration: 0.25, bounce: 0.15)
    public static let pressScale: CGFloat = 0.97
    /// 使用者直接操作的切換：換工具、開關鍵盤、提示淡入淡出。
    public static let quick = Animation.snappy(duration: 0.25)
    /// 原地的狀態改變、區塊出現或消失。
    public static let state = Animation.smooth(duration: 0.35)
    /// 整個畫面互換（配對完成進主畫面）。
    public static let screen = Animation.smooth(duration: 0.45)
}

/// 區塊出現：淡入，同時往上移 8 點。「減少動態效果」打開時只淡入。
private struct AppearModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden && !reduceMotion ? 8 : 0)
    }
}

extension AnyTransition {
    /// 錯誤、提示、整塊內容出現或消失都用這一種（搭配 `Motion.state`）。
    public static var appear: AnyTransition {
        .modifier(active: AppearModifier(hidden: true), identity: AppearModifier(hidden: false))
    }
}

/// 按下縮一點；「減少動態效果」打開時不縮。
public struct PressScale: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let pressed: Bool

    public init(pressed: Bool) {
        self.pressed = pressed
    }

    public func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion ? Motion.pressScale : 1)
            .animation(Motion.press, value: pressed)
    }
}

extension View {
    public func pressScale(_ pressed: Bool) -> some View {
        modifier(PressScale(pressed: pressed))
    }
}
