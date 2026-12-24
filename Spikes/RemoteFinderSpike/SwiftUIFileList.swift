import CoreTransferable
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// S3：SwiftUI Table 版本，用於與 NSTableView 比較拖出與效能。
struct SwiftUIFileList: View {
    let model: SpikeModel
    @State private var selection = Set<FakeItem.ID>()
    @State private var quickLookURL: URL?

    var body: some View {
        Table(of: FakeItem.self, selection: $selection) {
            TableColumn("名稱") { item in
                Label(item.name, systemImage: item.isFolder ? "folder" : "doc")
            }
            .width(min: 160, ideal: 280)
            TableColumn("大小") { item in
                Text(item.isFolder ? "--" : item.size.formatted(.byteCount(style: .file)))
            }
            .width(90)
            TableColumn("修改日期") { item in
                Text(item.modified.formatted(date: .numeric, time: .shortened))
            }
            .width(150)
            TableColumn("種類") { item in Text(item.kindText) }
                .width(120)
        } rows: {
            ForEach(model.items) { item in
                TableRow(item)
                    .draggable(SpikeTransfer(item: item, model: model))
            }
        }
        .onKeyPress(.space) {
            toggleQuickLook()
            return .handled
        }
        .quickLookPreview($quickLookURL)
    }

    private func toggleQuickLook() {
        if quickLookURL != nil {
            quickLookURL = nil
            return
        }
        guard let id = selection.first, let item = model.item(id: id) else { return }
        model.note("SwiftUI 空白鍵：\(item.name)")
        Task {
            quickLookURL = try? await model.ensureLocal(item, reason: "SwiftUI Quick Look")
        }
    }
}

/// 拖出用 Transferable：觀察 exporting closure 是在拖曳開始還是放開後才被呼叫
struct SpikeTransfer: Transferable {
    let item: FakeItem
    let model: SpikeModel

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { transfer in
            await transfer.model.note("SwiftUI export closure 被呼叫：\(transfer.item.name)")
            let url = try await transfer.model.ensureLocal(transfer.item, reason: "SwiftUI 拖出")
            await transfer.model.note("SwiftUI export 回傳檔案：\(url.lastPathComponent)")
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
        .suggestedFileName { $0.item.name }
    }
}
