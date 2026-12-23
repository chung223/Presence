import PresenceLink
import SwiftUI

/// 掃到的東西怎麼處理。相機每秒看好幾次，同一個錯的碼不要一直震；掃對了就不再理其他的。
struct ScanGate {
    enum Outcome: Equatable {
        case ignored, wrong
        case found(PairingInfo)
    }

    static let quiet: TimeInterval = 1.5

    private var last: (code: String, at: Date)?
    private var done = false

    mutating func read(_ code: String, at now: Date) -> Outcome {
        guard !done else { return .ignored }
        if let info = PairingInfo(qrString: code) {
            done = true
            return .found(info)
        }
        if let last, last.code == code, (0..<Self.quiet).contains(now.timeIntervalSince(last.at)) { return .ignored }
        last = (code, now)
        return .wrong
    }
}

/// 掃描 Mac 上的 QR code。掃錯不關畫面，換一句話就能繼續掃；掃對了先打勾、說是哪一台，再進主畫面。
struct ScannerView: View {
    /// 掃到配對碼的內容；回傳 false 表示沒有配對成功。
    let pair: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    /// nil 是還在問。
    @State private var allowed: Bool?
    @State private var gate = ScanGate()
    @State private var wrongCount = 0
    @State private var showsWrong = false
    @State private var found: PairingInfo?

    /// 看畫面用（預設都不用給）。
    init(allowed: Bool? = nil, showsWrong: Bool = false, found: PairingInfo? = nil, pair: @escaping (String) -> Bool) {
        self.pair = pair
        _allowed = State(initialValue: allowed)
        _showsWrong = State(initialValue: showsWrong)
        _found = State(initialValue: found)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Palette.background.ignoresSafeArea()
                if allowed == true {
                    QRCamera(onRead: read, onUnavailable: { allowed = false })
                        .ignoresSafeArea()
                        .overlay(alignment: .top) { prompt }
                        .overlay { if let found { success(found) } }
                } else if allowed == false {
                    noCamera
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", systemImage: "xmark") { dismiss() }
                }
            }
        }
        // 相機畫面多半很暗
        .preferredColorScheme(.dark)
        .animation(Motion.state, value: showsWrong)
        .animation(Motion.state, value: found)
        .sensoryFeedback(.warning, trigger: wrongCount)
        .sensoryFeedback(.success, trigger: found) { _, found in found != nil }
        .task { if allowed == nil { allowed = await QRCamera.requestAccess() } }
        .onChange(of: scenePhase) { _, phase in
            // 從系統設定回來，可能剛打開相機權限
            if phase == .active, allowed == false { Task { allowed = await QRCamera.requestAccess() } }
        }
        // 讓人看到打勾和 Mac 的名稱，再換畫面；這段時間按了取消就不配對
        .task(id: found) {
            guard let found else { return }
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            dismiss()
            _ = pair(found.qrString)
        }
    }

    private func read(_ code: String) {
        switch gate.read(code, at: Date()) {
        case .ignored: break
        case .wrong:
            wrongCount += 1
            showsWrong = true
        case .found(let info): found = info
        }
    }

    private var prompt: some View {
        Label {
            WordText(showsWrong ? String(localized: "這不是 Presence 的配對 QR code。") : String(localized: "對準 Mac 上的 QR code"))
        } icon: {
            Image(systemName: showsWrong ? "exclamationmark.triangle.fill" : "qrcode.viewfinder")
                .foregroundStyle(showsWrong ? Palette.warn : .primary)
                .contentTransition(.symbolEffect(.replace))
        }
        .font(.headline)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: .capsule)
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .opacity(found == nil ? 1 : 0)
    }

    private func success(_ info: PairingInfo) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark")
                .font(.system(size: 40, weight: .semibold))
                .tintedCircle(Palette.near, diameter: 92)
            Text(verbatim: info.macName)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .background(.regularMaterial, in: .rect(cornerRadius: 30, style: .continuous))
        .padding(.horizontal, 40)
        .accessibilityElement(children: .combine)
        .transition(.appear)
    }

    private var noCamera: some View {
        ContentUnavailableView {
            Label("沒有相機權限", systemImage: "camera.fill")
        } description: {
            Text("到設定裡允許使用相機")
        } actions: {
            Button("打開設定") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Palette.filledAccent)
        }
    }
}
