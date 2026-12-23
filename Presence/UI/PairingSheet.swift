import CoreImage.CIFilterBuiltins
import PresenceLink
import SwiftUI

/// 配對 iPhone 的視窗：左邊先裝 App，右邊掃配對碼。「iPhone 遙控」頁與總覽都直接打開這一個。
struct PairingSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pairingCode: NSImage?
    /// 每換一個配對碼就加一，等待的時間重新算。
    @State private var attempt = 0
    @State private var showsHelp = false

    /// 不分地區的網址，會自動打開使用者那一區的 App Store。
    static let appStoreURL = "https://apps.apple.com/app/id6822611221"
    private static let appStoreCode = qrCode(appStoreURL)
    /// 等這麼久還沒連上，多半是手機那邊少做了一步，才把提示拿出來。
    private static let helpDelay: Duration = .seconds(20)

    var body: some View {
        let link = model.link
        // 上一次配對成功的結果會留著：這次的配對碼產生之前不算，否則一打開會先閃一下「配對完成」
        let isCompleted = link.pairingCompleted && pairingCode != nil
        Group {
            if isCompleted {
                completed.transition(.appear)
            } else {
                waiting
            }
        }
        .padding(24)
        .frame(width: 560)
        .animation(Motion.state, value: isCompleted)
        .animation(Motion.state, value: showsHelp)
        .task(id: attempt) {
            pairingCode = Self.qrCode(link.beginPairing().qrString)
            showsHelp = false
            do { try await Task.sleep(for: Self.helpDelay) } catch { return }
            showsHelp = true
        }
        .onDisappear { link.cancelPairing() }
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("配對 iPhone").font(.title2.weight(.semibold))
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 24) {
                    step(1, "在 iPhone 裝 Presence Remote") {
                        code(Self.appStoreCode, size: 96, padding: 8)
                            .accessibilityLabel("App Store 的 QR code")
                    }
                    step(2, "打開它，掃右邊的配對碼") {
                        Text("不要拍給別人").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                code(pairingCode, size: 240, padding: 8)
                    .accessibilityLabel("配對碼")
            }
            if showsHelp {
                HStack(spacing: 12) {
                    Label("iPhone 藍牙要打開，Presence Remote 要在畫面上", systemImage: "lightbulb")
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("換一個配對碼") { attempt += 1 }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                .transition(.appear)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("等待 iPhone 連線…").foregroundStyle(.secondary)
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var completed: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(Palette.near)
                .accessibilityHidden(true)
            Text("配對完成").font(.title2.weight(.semibold))
            VStack(spacing: 4) {
                Text("現在可以用 iPhone 和手錶控制這台 Mac")
                if model.requiresCompanionConfirmation {
                    Text("之後解鎖前會先問這支 iPhone")
                }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            Button("完成") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .padding(.top, 8)
                // 一顆按鈕只能有一個快捷鍵：Esc 也要能關
                .background {
                    Button(action: { dismiss() }) { EmptyView() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private func step(_ number: Int, _ title: LocalizedStringKey, @ViewBuilder detail: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)")
                .font(.callout.weight(.semibold))
                .tintedCircle(Palette.accent, diameter: 22)
            VStack(alignment: .leading, spacing: 10) {
                Text(title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                detail()
            }
        }
    }

    /// 深色版也要白底：QR code 四周沒有留白，手機會掃不到。
    private func code(_ image: NSImage?, size: CGFloat, padding: CGFloat) -> some View {
        Group {
            if let image {
                Image(nsImage: image).interpolation(.none).resizable()
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .padding(padding)
        .background(.white, in: .rect(cornerRadius: 12))
        .cardBorder(cornerRadius: 12)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
    }

    static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
