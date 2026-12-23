import ImageIO
import PresenceCore
import PresenceLink
import SwiftUI

struct HistoryView: View {
    let log: EventLog
    @State private var confirmingClear = false
    /// 點開來看花了多久的那幾筆。
    @State private var expanded: Set<UUID> = []
    /// 「今天」「昨天」照這一天算；視窗開著過了午夜要跟著換。
    @State private var today = Date()

    var body: some View {
        List {
            ForEach(log.days()) { day in
                Section {
                    ForEach(day.items) { entry in
                        HistoryRow(entry: entry, isExpanded: expanded.contains(entry.id)) {
                            withAnimation(Motion.state) { expanded.formSymmetricDifference([entry.id]) }
                        }
                        // 下一天的標題自己有線，最後一筆再畫就重複了
                        .listRowSeparator(entry.id == day.items.last?.id ? .hidden : .automatic, edges: .bottom)
                    }
                } header: {
                    HStack {
                        Text(day.title(now: today))
                        Spacer()
                        if day.lockCount > 0 {
                            Text("鎖定 \(day.lockCount) 次").fontWeight(.regular).monospacedDigit()
                        }
                    }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if log.entries.isEmpty {
                ContentUnavailableView("還沒有事件", systemImage: "clock.arrow.circlepath",
                                       description: Text("離開一次再回來，這裡就會有紀錄"))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            today = Date()
        }
        .navigationTitle("紀錄")
        .toolbar {
            if let url = log.fileLocation {
                Button("在 Finder 顯示", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            Button("清除", systemImage: "trash") { confirmingClear = true }
                .disabled(log.entries.isEmpty)
        }
        .confirmationDialog("要清除所有紀錄嗎？", isPresented: $confirmingClear) {
            Button("清除", role: .destructive) { log.clear() }
        }
    }
}

private struct HistoryRow: View {
    let entry: EventLog.Entry
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        let parts = entry.trace?.parts ?? []
        VStack(alignment: .leading, spacing: 10) {
            if parts.isEmpty {
                summary(hasDetail: false)
            } else {
                Button(action: toggle) { summary(hasDetail: true).contentShape(.rect) }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text("這次解鎖花了多久"))
                    .accessibilityValue(isExpanded ? Text("已展開") : Text("已收合"))
                if isExpanded {
                    UnlockTimeline(parts: parts)
                        .padding(.leading, 40)
                        .padding(.trailing, 20)
                        .padding(.bottom, 4)
                        .transition(.opacity)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func summary(hasDetail: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind.symbol)
                .font(.system(size: 13, weight: .medium))
                .tintedCircle(entry.kind.tint, diameter: 28)
                .accessibilityHidden(true)
            Text(entry.message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            if let path = entry.attachment { PhotoThumbnail(path: path) }
            // 秒數平常用不到，停在上面才看得到
            Text(entry.date, format: .dateTime.hour().minute())
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .help(entry.date.formatted(date: .abbreviated, time: .standard))
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 12)
                // 沒得點開的也留著位置，時間才會對齊
                .opacity(hasDetail ? 1 : 0)
                .accessibilityHidden(true)
        }
    }
}

/// 拍照存證的縮圖，按了打開原圖。相機的照片有好幾 MB，縮小的工作放在背景，捲動才不會頓。
private struct PhotoThumbnail: View {
    let path: String
    @State private var image: CGImage?
    /// 照片只留 30 天，紀錄可能留得更久：檔案不在就什麼都不放。
    @State private var isMissing = false

    private static let size = CGSize(width: 56, height: 36)

    var body: some View {
        if !isMissing {
            Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFill().transition(.opacity)
                    }
                }
                .frame(width: Self.size.width, height: Self.size.height)
                .clipShape(.rect(cornerRadius: 6))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("查看照片")
            .accessibilityLabel("查看照片")
            .task(id: path) {
                let loaded = await Self.thumbnail(path, pixels: Int(Self.size.width * 3))
                withAnimation(Motion.quick) { image = loaded }
                isMissing = loaded == nil
            }
        }
    }

    @concurrent
    private nonisolated static func thumbnail(_ path: String, pixels: Int) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }
}
