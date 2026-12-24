import AppKit
import RemoteKitTransfer
import SwiftUI
import UniformTypeIdentifiers

/// 工具列的傳輸按鈕（F10）：進行中時顯示整體進度環，點一下打開傳輸面板。
/// 有新的傳輸加入時由 `ContentView` 自動打開（同 Safari 的下載項目）。
struct TransferToolbarButton: View {
    let transfers: TransferListModel
    @Bindable var window: WindowState

    // 這個 body 不讀取 transfers 的任何值：body 重算會讓 toolbar item 重建並關閉已打開的 popover，
    // 因此會變動的進度環與輔助說明都放在 `TransferIcon` 裡，只有它會隨傳輸更新。
    var body: some View {
        Button {
            window.isTransfersPresented.toggle()
        } label: {
            Label {
                Text("傳輸")
            } icon: {
                TransferIcon(transfers: transfers)
            }
        }
        .help("顯示傳輸（⌥⌘L）")
        .popover(isPresented: $window.isTransfersPresented, arrowEdge: .bottom) {
            TransferPanelView(transfers: transfers)
        }
    }
}

/// 下載圖示；進行中時外圈是整體進度，有失敗項目時右上角有紅點
private struct TransferIcon: View {
    let transfers: TransferListModel

    var body: some View {
        let isActive = transfers.remainingCount > 0
        let fraction = transfers.overallFraction
        ZStack {
            Image(systemName: "arrow.down.circle")
                .symbolRenderingMode(.hierarchical)
            Circle()
                .trim(from: 0, to: max(0.02, fraction ?? 0))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(-1)
                .opacity(isActive && fraction != nil ? 1 : 0)
        }
        .overlay(alignment: .topTrailing) {
            Circle().fill(.red).frame(width: 6, height: 6).offset(x: 2, y: -2)
                .opacity(transfers.failedCount > 0 && !isActive ? 1 : 0)
        }
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        if transfers.remainingCount > 0 { return "剩餘 \(transfers.remainingCount) 項" }
        if transfers.failedCount > 0 { return "\(transfers.failedCount) 項失敗" }
        return ""
    }
}

/// 傳輸面板（popover）：每項傳輸一列，底部是摘要與整批操作
struct TransferPanelView: View {
    let transfers: TransferListModel

    var body: some View {
        VStack(spacing: 0) {
            if transfers.records.isEmpty {
                ContentUnavailableView {
                    Label("沒有傳輸項目", systemImage: "arrow.down.circle")
                } description: {
                    Text("拖到 Finder 即可下載，從 Finder 拖入即可上傳。")
                }
                .frame(width: 360, height: 180)
            } else {
                // 尺寸只隨項目數改變：列高固定、進度條位置保留，避免完成時 popover 縮放而被系統關閉
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(transfers.records.reversed()) { record in
                            TransferRow(record: record, transfers: transfers)
                            Divider().padding(.leading, 54)
                        }
                    }
                }
                .frame(width: 400, height: min(CGFloat(transfers.records.count) * (TransferRow.height + 1), 372))
                Divider()
                footer
            }
        }
    }

    private var footer: some View {
        HStack {
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("全部取消") { transfers.cancelAll() }
                .disabled(transfers.remainingCount == 0)
            Button("清除") { transfers.clearFinished() }
                .disabled(!transfers.hasFinished)
                .help("從清單移除已完成、失敗與已取消的項目")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var summary: String {
        let remaining = transfers.remainingCount
        let failed = transfers.failedCount
        var parts: [String] = []
        if remaining > 0 { parts.append("剩餘 \(remaining) 項") }
        if failed > 0 { parts.append("\(failed) 項失敗") }
        return parts.isEmpty ? "全部完成" : parts.joined(separator: "，")
    }
}

/// 一項傳輸：圖示、名稱、進度條、狀態文字、操作按鈕
struct TransferRow: View {
    static let height: CGFloat = 64
    let record: TransferRecord
    let transfers: TransferListModel

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: TransferIconCache.icon(for: record))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(record.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // 資料夾列出內容時為不定進度條，之後轉為確定進度條（progress-indicators.md）；
                // 結束後保留位置只隱藏，列高不變
                ProgressView(value: showsProgressBar ? record.fractionCompleted : 1)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .opacity(showsProgressBar ? 1 : 0)
                    .accessibilityHidden(!showsProgressBar)
                Text((record.uploadDestination == nil ? "" : "上傳 · ") + TransferText.status(record))
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(statusHelp)
            }
            Spacer(minLength: 4)
            actionButton
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .contentShape(Rectangle())
        .contextMenu { contextMenu }
        .accessibilityElement(children: .combine)
    }

    private var showsProgressBar: Bool {
        switch record.state {
        case .queued, .scanning, .running: true
        default: false
        }
    }

    private var statusColor: Color {
        if case .failed = record.state { return .red }
        if record.warning != nil { return .orange }
        return .secondary
    }

    private var statusHelp: String {
        if case let .failed(message) = record.state { return message }
        if let warning = record.warning { return warning }
        guard !record.skipped.isEmpty else { return "" }
        let shown = record.skipped.prefix(20).joined(separator: "\n")
        let more = record.skipped.count > 20 ? "\n…另有 \(record.skipped.count - 20) 項" : ""
        return "略過的項目：\n\(shown)\(more)"
    }

    @ViewBuilder
    private var actionButton: some View {
        switch record.state {
        case .queued, .scanning, .running:
            iconButton("取消", "xmark.circle.fill") { transfers.cancel(record.id) }
        case .failed, .cancelled:
            iconButton("重試", "arrow.clockwise.circle.fill") { transfers.retry(record.id) }
        case .completed:
            if record.uploadDestination == nil {
                iconButton("在 Finder 中顯示", "magnifyingglass.circle.fill") { reveal() }
            }
        }
    }

    private func iconButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(title)
    }

    @ViewBuilder
    private var contextMenu: some View {
        switch record.state {
        case .queued, .scanning, .running:
            Button("取消") { transfers.cancel(record.id) }
        case .failed, .cancelled:
            Button("重試") { transfers.retry(record.id) }
        case .completed:
            if record.uploadDestination == nil { Button("在 Finder 中顯示") { reveal() } }
        }
    }

    private func reveal() {
        let url = record.destination
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSSound.beep()
        }
    }
}

/// 狀態文字（台灣繁體中文；數字依系統地區格式）
enum TransferText {
    static func status(_ r: TransferRecord) -> String {
        switch r.state {
        case .queued:
            return "等待其他傳輸完成…"
        case .scanning:
            return "正在列出資料夾內容…"
        case .running:
            var parts: [String] = []
            if r.isDirectory { parts.append("\(r.completedFiles) / \(r.totalFiles) 個檔案") }
            parts.append(bytes(r.transferredBytes) + (r.totalBytes.map { " / " + bytes($0) } ?? ""))
            if let speed = r.bytesPerSecond { parts.append(bytes(UInt64(speed)) + "/秒") }
            if let remaining = r.secondsRemaining { parts.append("剩約 " + duration(remaining)) }
            return parts.joined(separator: "，")
        case .completed:
            if r.warning != nil { return "已完成，清理暫存位置時發生錯誤" }
            if r.uploadDestination != nil, !r.skipped.isEmpty { return "已略過" }
            var text = bytes(r.transferredBytes)
            if r.isDirectory { text = "\(r.completedFiles) 個檔案，" + text }
            if !r.skipped.isEmpty { text += "，略過 \(r.skipped.count) 項" }
            return text
        case let .failed(message):
            return message
        case .cancelled:
            return "已取消"
        }
    }

    static func bytes(_ value: UInt64) -> String {
        Int64(clamping: value).formatted(.byteCount(style: .file))
    }

    static func duration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        return Duration.seconds(s).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated,
                                                    maximumUnitCount: 1))
    }
}

/// 依副檔名取得系統圖示
@MainActor
enum TransferIconCache {
    private static var cache: [String: NSImage] = [:]

    static func icon(for record: TransferRecord) -> NSImage {
        if record.isDirectory { return cached("/folder") { NSWorkspace.shared.icon(for: .folder) } }
        let ext = (record.displayName as NSString).pathExtension.lowercased()
        return cached(ext) {
            NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
    }

    private static func cached(_ key: String, _ make: () -> NSImage) -> NSImage {
        if let image = cache[key] { return image }
        let image = make()
        cache[key] = image
        return image
    }
}
