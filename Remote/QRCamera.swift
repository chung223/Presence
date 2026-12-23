import AVFoundation
import SwiftUI
import VisionKit

/// 相機畫面：用 VisionKit 掃 QR code，看到什麼就回傳什麼，要不要繼續掃由外面決定。
struct QRCamera: UIViewControllerRepresentable {
    let onRead: (String) -> Void
    /// 掃不下去了：使用者關掉相機權限，或「螢幕使用時間」不准用相機。
    let onUnavailable: () -> Void

    /// 模擬器沒有相機。
    static var isSupported: Bool { DataScannerViewController.isSupported }

    /// 還沒問過就先問。直接開相機的話，拒絕過的人只會看到一片黑。
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do {
            try scanner.startScanning()
        } catch {
            // 現在正在建立畫面，不能馬上改外面的狀態
            Task { onUnavailable() }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var parent: QRCamera

        init(_ parent: QRCamera) {
            self.parent = parent
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                if let text = code.payloadStringValue { parent.onRead(text) }
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            parent.onUnavailable()
        }
    }
}
