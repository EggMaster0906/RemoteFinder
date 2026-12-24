import SwiftUI

@main
struct RemoteFinderSpikeApp: App {
    @State private var model = SpikeModel()

    var body: some Scene {
        WindowGroup("RemoteFinder Spike") {
            ContentView(model: model)
                .frame(minWidth: 1100, minHeight: 650)
        }
    }
}

struct ContentView: View {
    @Bindable var model: SpikeModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Button("30 筆") { model.generate(count: 30) }
                Button("10,000 筆") { model.generate(count: 10_000) }
                HStack {
                    Text("模擬下載延遲")
                    Slider(value: $model.downloadDelay, in: 0...3, step: 0.5).frame(width: 140)
                    Text(String(format: "%.1fs", model.downloadDelay)).monospacedDigit()
                }
                Toggle("未就緒時顯示 placeholder", isOn: $model.usePlaceholderWhileLoading)
                Spacer()
                Text("\(model.items.count) 筆").foregroundStyle(.secondary)
            }
            .padding(8)
            Divider()
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("NSTableView（空白鍵＝QLPreviewPanel；可拖到 Finder）").font(.caption).padding(4)
                    AppKitFileList(model: model)
                }
                .frame(minWidth: 400)
                VStack(alignment: .leading, spacing: 0) {
                    Text("SwiftUI Table（空白鍵＝quickLookPreview；可拖到 Finder）").font(.caption).padding(4)
                    SwiftUIFileList(model: model)
                }
                .frame(minWidth: 400)
            }
            Divider()
            ScrollViewReader { proxy in
                List(model.log) { line in
                    Text("\(line.time.formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3))))  \(line.text)")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .id(line.id)
                }
                .frame(height: 160)
                .onChange(of: model.log.count) {
                    if let last = model.log.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }
}
