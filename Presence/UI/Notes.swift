import SwiftUI

/// 設定頁的說明：一項一行，前面一個圖示，不寫成段落。掃一眼就知道重點。
struct Notes: View {
    private let rows: [(symbol: String, text: LocalizedStringKey)]

    init(_ rows: (symbol: String, text: LocalizedStringKey)...) {
        self.rows = rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(rows, id: \.symbol) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: row.symbol)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(row.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
