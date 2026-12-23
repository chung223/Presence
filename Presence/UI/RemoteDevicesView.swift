import PresenceLink
import SwiftUI

/// 配對 iPhone 的 Presence Remote；手錶會透過 iPhone 取得同一組配對。
struct RemoteDevicesView: View {
    let model: AppModel
    @State private var showingPairing = false
    @State private var testing = false
    @State private var testResult: String?
    @State private var unpairing: PairedDevice?

    var body: some View {
        let link = model.link
        Form {
            Section {
                ForEach(link.devices) { device in
                    HStack(spacing: 12) {
                        Image(systemName: "iphone")
                            .font(.title2)
                            .foregroundStyle(link.connected[device.id] != nil ? AnyShapeStyle(Palette.near) : AnyShapeStyle(.secondary))
                            .frame(width: 28)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name ?? String(localized: "未命名裝置"))
                            Text(detail(for: device, connectedName: link.connected[device.id]))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("解除配對", role: .destructive) { unpairing = device }
                    }
                }
                if link.devices.isEmpty {
                    LabeledContent("還沒有配對任何裝置") {
                        Button("配對 iPhone…") { showingPairing = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    LabeledContent("加入 iPhone") {
                        Button("配對新的 iPhone…") { showingPairing = true }
                    }
                    LabeledContent {
                        HStack {
                            if testing { ProgressView().controlSize(.small) }
                            Button("測試") {
                                testing = true
                                Task {
                                    testResult = await model.testCompanionConfirmation()
                                    testing = false
                                }
                            }
                            .disabled(testing)
                        }
                    } label: {
                        Text("試試看 iPhone 會不會回應")
                        if let testResult { Text(testResult) }
                    }
                }
            } header: {
                Text("已配對的裝置")
            } footer: {
                Notes(("lock.iphone", "用 iPhone、手錶鎖定或暫停，藍牙直連、全程加密"))
            }

            Section {
                Toggle(isOn: Binding(
                    get: { model.preferences.allowPresenter },
                    set: {
                        model.preferences.allowPresenter = $0
                        if $0 { Accessibility.requestIfNeeded() }
                    }
                )) {
                    Text("允許簡報遙控")
                    if link.devices.isEmpty { Text("先配對 iPhone") }
                }
                // 解除最後一支之後還開著的話要關得掉，不然下一支一配對就能操作
                .disabled(link.devices.isEmpty && !model.preferences.allowPresenter)
                if model.preferences.allowPresenter, !model.accessibilityGranted {
                    LabeledContent("需要輔助使用權限才能翻頁") {
                        Button("允許…") { Accessibility.allow() }
                    }
                }
            } header: {
                Text("簡報遙控")
            } footer: {
                Notes(("play.rectangle", "翻頁、開始與結束播放、黑畫面；iPhone 與手錶需要 Presence Pro，Mac 免費"))
            }

            Section {
                Toggle(isOn: Binding(
                    get: { model.preferences.allowRemoteInput },
                    set: {
                        model.preferences.allowRemoteInput = $0
                        if $0 { Accessibility.requestIfNeeded() }
                    }
                )) {
                    Text("允許 iPhone 操作")
                    if link.devices.isEmpty { Text("先配對 iPhone") }
                }
                .disabled(link.devices.isEmpty && !model.preferences.allowRemoteInput)
                if model.preferences.allowRemoteInput, !model.accessibilityGranted {
                    LabeledContent("需要輔助使用權限") {
                        Button("允許…") { Accessibility.allow() }
                    }
                }
            } header: {
                Text("觸控板與鍵盤")
            } footer: {
                Notes(("exclamationmark.triangle", "iPhone 能操作整台 Mac，所以預設關閉"))
            }
        }
        .formStyle(.grouped)
        .navigationTitle("iPhone 遙控")
        // 打開開關帶出權限那一列
        .animation(Motion.state, value: model.preferences.allowPresenter)
        .animation(Motion.state, value: model.preferences.allowRemoteInput)
        .animation(Motion.state, value: testResult)
        .sheet(isPresented: $showingPairing) { PairingSheet(model: model) }
        .confirmationDialog(unpairTitle, isPresented: Binding(
            get: { unpairing != nil },
            set: { if !$0 { unpairing = nil } }
        ), presenting: unpairing) { device in
            Button("解除配對", role: .destructive) { link.remove(device.id) }
            Button("保留", role: .cancel) {}
        } message: { _ in
            Text(unpairMessage)
        }
    }

    private var unpairTitle: String {
        String(localized: "解除配對「\(unpairing?.name ?? String(localized: "未命名裝置"))」？")
    }

    private var unpairMessage: String {
        // 最後一支、而且解鎖前會先問 iPhone：解除後就不會問了
        if model.link.devices.count == 1, model.requiresCompanionConfirmation {
            return String(localized: "這支 iPhone 就不能再遙控這台 Mac。之後自動解鎖不會先經過 iPhone 確認")
        }
        return String(localized: "這支 iPhone 就不能再遙控這台 Mac")
    }

    private func detail(for device: PairedDevice, connectedName: String?) -> String {
        if let connectedName {
            // 手錶用同一組配對連進來時，名稱才跟上面那一行不同
            return connectedName == device.name ? String(localized: "已連線") : String(localized: "已連線（\(connectedName)）")
        }
        if let seen = device.lastSeen {
            return String(localized: "上次連線：\(seen.formatted(.relative(presentation: .named)))")
        }
        return String(localized: "配對於 \(device.createdAt.formatted(date: .abbreviated, time: .shortened))")
    }
}
