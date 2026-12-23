import PresenceLink
import SwiftUI

/// 還沒配對時的第一頁：兩張圖卡說要做什麼，一顆按鈕開始掃描。
struct OnboardingView: View {
    let model: RemoteModel
    @State private var scanning = false

    /// 模擬器沒有相機；截圖的示範模式照樣顯示成可以按。
    private var scannerAvailable: Bool {
        #if DEBUG
        if RemoteModel.isDemo { return true }
        #endif
        return QRCamera.isSupported
    }

    /// 給還沒在 Mac 上裝 Presence 的人：用 AirDrop 傳過去，在 Mac 上打開就是下載頁。
    private static let macDownload = URL(string: "https://github.com/chung223/Presence/releases/latest")!

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 56, weight: .medium))
                        .tintedCircle(Palette.accent, diameter: 136)
                        .accessibilityHidden(true)
                    Text(verbatim: "Presence Remote")
                        .font(.largeTitle.bold())
                        .padding(.top, 22)
                    WordText(String(localized: "用 iPhone 和手錶控制你的 Mac"))
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    Spacer(minLength: 28)
                    VStack(spacing: 12) {
                        // 路徑跟 Mac 上的名稱一字不差，照著點就到
                        step(symbol: "laptopcomputer", title: String(localized: "在 Mac 打開 Presence"),
                             detail: String(localized: "iPhone 遙控 › 配對新的 iPhone"))
                        step(symbol: "qrcode", title: String(localized: "掃描 Mac 上的 QR code"))
                    }
                    Spacer(minLength: 28)
                    actions
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { Palette.background.ignoresSafeArea() }
        .sheet(isPresented: $scanning) { ScannerView { model.pair(with: $0) } }
    }

    private func step(symbol: String, title: String, detail: String? = nil) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
                .tintedCircle(Palette.accent, diameter: 56)
            VStack(alignment: .leading, spacing: 3) {
                WordText(title).font(.headline)
                if let detail { WordText(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(Palette.card, in: .rect(cornerRadius: 26, style: .continuous))
        .cardBorder(cornerRadius: 26)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var actions: some View {
        if scannerAvailable {
            Button {
                scanning = true
            } label: {
                Label("掃描 QR code", systemImage: "qrcode.viewfinder")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.extraLarge)
            .tint(Palette.filledAccent)
        } else {
            // 按鈕灰掉看不出原因，直接說
            WordText(String(localized: "這台裝置不能用相機掃描 QR code"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        ShareLink(item: Self.macDownload) {
            Label {
                WordText(String(localized: "Mac 還沒有 Presence？傳下載連結"))
            } icon: {
                Image(systemName: "square.and.arrow.up")
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(.top, 18)
    }
}
