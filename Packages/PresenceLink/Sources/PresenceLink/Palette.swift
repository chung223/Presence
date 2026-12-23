import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 全產品唯一一份顏色：Mac、iPhone、手錶、小工具都從這裡拿。畫面裡不要另外寫色碼，也不要用 `.green`、`.orange`
/// 這類系統色：它們在淺色底上的對比只有 2 左右，看不清楚。
///
/// 每個顏色都算過對比（見 `SharedRulesTests`）：當文字放在卡片上至少 4.5，圖示放在自己的圓底上至少 3。改色碼要一起跑測試。
/// 不在這裡的：雷射筆的紅、螢光筆的黃（要跟投影出來的一致），以及使用者在系統自選的強調色。
public enum Palette {
    // MARK: 狀態（文字、圖示都能用）

    /// 霧藍：連結、圖表、開關。
    public static let accent = Code.accent.color
    /// 鼠尾草綠：在附近、已連上。
    public static let near = Code.near.color
    /// 陶土：離開中、即將鎖定。要在淺底上寫陶土色的字也用這個，不要用 `clay`。
    public static let leaving = Code.leaving.color
    /// 赭黃：需要處理，但沒有壞。
    public static let warn = Code.warn.color
    /// 磚紅：失敗、電量快沒了。
    public static let error = Code.error.color
    /// 灰藍：暫停中。
    public static let paused = Code.paused.color

    // MARK: 底色（iPhone）

    public static let background = Code.background.color
    public static let card = Code.card.color

    // MARK: 主要動作

    /// 「立即鎖定」、下一頁和 Pro 按鈕。一個畫面只放一個，才知道要按哪裡。
    /// 上面用白字、不要加透明度，字放在下半部：上緣的對比只有 3.6，只夠放大圖示。
    public static let clayGradient = LinearGradient(colors: [Code.clayTop.color, Code.clayBottom.color],
                                                    startPoint: .top, endPoint: .bottom)
    /// 單色的陶土，給細框、發光這類不是字的地方。
    public static let clay = Code.clay.color
    /// 簡報、觸控板這些深色畫面上的按鈕，配黑字。
    public static let stageGradient = LinearGradient(colors: [Code.stageTop.color, Code.stageBottom.color],
                                                     startPoint: .top, endPoint: .bottom)
    /// 深色畫面底部的那一點暖光。
    public static let stageGlow = clay.opacity(0.10)

    // MARK: 圖示的圓底

    /// 圓底是圖示同一個顏色淡淡的一層。一般用 `tintedCircle(_:diameter:)` 就好，形狀不是圓的才自己拿這個。
    public static func glyphOpacity(_ scheme: ColorScheme) -> Double {
        scheme == .dark ? glyphOpacityDark : glyphOpacityLight
    }

    static let glyphOpacityLight = 0.14
    static let glyphOpacityDark = 0.18

    // MARK: 邊框

    /// 卡片邊框平常很淡。使用者打開「增加對比」時加深，卡片的邊界要看得出來（對比 3 以上）。
    public static let borderOpacity = 0.09
    public static let borderOpacityIncreased = 0.45

    /// 不用 `Color.primary`：它在 Mac 上本身就帶透明度，再乘一次會比算好的淡。
    public static func border(_ contrast: ColorSchemeContrast) -> Color {
        Code.ink.color.opacity(contrast == .increased ? borderOpacityIncreased : borderOpacity)
    }

    // MARK: 色碼

    /// 一個顏色的淺色與深色色碼（0xRRGGBB）。
    public struct Swatch: Sendable, Equatable {
        public let light: UInt32
        public let dark: UInt32

        /// 跟著系統的淺色、深色換；手錶只有深色。
        public var color: Color {
            #if os(watchOS)
            return Color(rgb: dark)
            #elseif os(macOS)
            let (light, dark) = (light, dark)
            return Color(nsColor: NSColor(name: nil) { appearance in
                NSColor(Color(rgb: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light))
            })
            #else
            let (light, dark) = (light, dark)
            return Color(uiColor: UIColor { traits in
                UIColor(Color(rgb: traits.userInterfaceStyle == .dark ? dark : light))
            })
            #endif
        }
    }

    /// 只有算對比、填 Asset Catalog 時才需要直接看色碼；畫面用上面的顏色。
    public enum Code {
        public static let accent = Swatch(light: 0x4A6988, dark: 0x8FB0CC)
        public static let near = Swatch(light: 0x4C7056, dark: 0x9BBE9F)
        public static let leaving = Swatch(light: 0x925A3A, dark: 0xDBA682)
        public static let warn = Swatch(light: 0x7A6428, dark: 0xD1B874)
        public static let error = Swatch(light: 0x9C4E4A, dark: 0xDE9A95)
        public static let paused = Swatch(light: 0x536A83, dark: 0x94ABC2)

        public static let background = Swatch(light: 0xFBFAF7, dark: 0x121415)
        public static let card = Swatch(light: 0xF1EEE8, dark: 0x1E2123)

        public static let clayTop = Swatch(light: 0xBE7453, dark: 0xB56E4F)
        public static let clayBottom = Swatch(light: 0xA25A3E, dark: 0x96533A)
        public static let clay = Swatch(light: 0xA25A3E, dark: 0xB56E4F)
        public static let stageTop = Swatch(light: 0xC98563, dark: 0xC98563)
        public static let stageBottom = Swatch(light: 0xAE6446, dark: 0xAE6446)

        /// Mac App 的 Asset Catalog「AccentColor」照這組填。深色比 `accent` 暗：側邊欄選取的那一列是白字。
        public static let macAccent = Swatch(light: 0x4A6988, dark: 0x557C9F)

        static let ink = Swatch(light: 0x000000, dark: 0xFFFFFF)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }
}

/// 狀態圖示：圖示一個顏色，圓底是同一個顏色淡淡的一層。
public struct TintedCircle: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let tint: Color
    let diameter: CGFloat

    public init(tint: Color, diameter: CGFloat) {
        self.tint = tint
        self.diameter = diameter
    }

    public func body(content: Content) -> some View {
        content
            .foregroundStyle(tint)
            .frame(width: diameter, height: diameter)
            .background(tint.opacity(Palette.glyphOpacity(colorScheme)), in: .circle)
    }
}

/// 卡片的細邊框，「增加對比」打開時自動加深。
public struct CardBorder: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    let cornerRadius: CGFloat

    public init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Palette.border(contrast), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}

extension View {
    /// 放在 `Image(systemName:)` 後面；圖示大小照樣用 `.font` 設。
    public func tintedCircle(_ tint: Color, diameter: CGFloat) -> some View {
        modifier(TintedCircle(tint: tint, diameter: diameter))
    }

    public func cardBorder(cornerRadius: CGFloat) -> some View {
        modifier(CardBorder(cornerRadius: cornerRadius))
    }
}
