import PresenceLink
import SwiftUI

/// 開了會發通知的開關、但系統不讓 Presence 發通知時，放在那個開關下面。
/// 不說的話開關看起來開著，卻永遠不會響。
struct NotificationsOffRow: View {
    var body: some View {
        LabeledContent {
            Button("打開設定") { Notifier.openSettings() }
        } label: {
            Label("通知沒有打開", systemImage: "bell.slash").foregroundStyle(Palette.warn)
        }
    }
}
