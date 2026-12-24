import AppKit
import Foundation
import Observation
import os
import UniformTypeIdentifiers

let spikeLogger = Logger(subsystem: "com.eggmaster.RemoteFinder", category: "spike")

/// 假的遠端項目
struct FakeItem: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let size: UInt64
    let modified: Date
    let isFolder: Bool

    var kindText: String {
        if isFolder { return "資料夾" }
        let ext = (name as NSString).pathExtension
        return UTType(filenameExtension: ext)?.localizedDescription ?? ext
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}

/// 模擬「遠端」：下載有延遲，下載結果放到 $TMPDIR 下的快取資料夾並保留原始副檔名。
@MainActor
@Observable
final class SpikeModel {
    var items: [FakeItem] = []
    var downloadDelay: Double = 1.5
    var usePlaceholderWhileLoading = false
    var log: [LogLine] = []
    /// NSTableView 與 SwiftUI Table 共用的選取（各自也有自己的）
    private(set) var readyURLs: [Int: URL] = [:]
    private var inFlight: [Int: Task<URL, Error>] = [:]

    let cacheRoot: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("RemoteFinderSpike/cache", isDirectory: true)

    init() {
        try? FileManager.default.removeItem(at: cacheRoot)
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        generate(count: 30)
    }

    func note(_ text: String) {
        spikeLogger.info("\(text, privacy: .public)")
        log.append(LogLine(time: Date(), text: text))
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    func generate(count: Int) {
        let start = Date()
        let samples = ["README.md", "notes.md", "plain.txt", "picture.png", "document.pdf", "config.json", "中文說明.md"]
        var result: [FakeItem] = []
        result.reserveCapacity(count)
        let now = Date()
        for i in 0..<count {
            let isFolder = i % 10 == 9
            let name = isFolder
                ? String(format: "folder-%05d", i)
                : String(format: "%05d-", i) + samples[i % samples.count]
            result.append(FakeItem(id: i, name: name, size: isFolder ? 0 : UInt64(1_000 + i * 37),
                                   modified: now.addingTimeInterval(Double(-i * 60)), isFolder: isFolder))
        }
        items = result
        readyURLs = [:]
        inFlight.values.forEach { $0.cancel() }
        inFlight = [:]
        note(String(format: "產生 %d 筆假資料（%.3fs）", count, Date().timeIntervalSince(start)))
    }

    func item(id: Int) -> FakeItem? { items.indices.contains(id) ? items[id] : nil }

    func readyURL(for item: FakeItem) -> URL? { readyURLs[item.id] }

    /// 模擬下載到快取；同一項目只下載一次
    func ensureLocal(_ item: FakeItem, reason: String) async throws -> URL {
        if let url = readyURLs[item.id] { return url }
        if let task = inFlight[item.id] { return try await task.value }
        let delay = downloadDelay
        let dir = cacheRoot.appendingPathComponent("\(item.id)", isDirectory: true)
        note("開始模擬下載 \(item.name)（\(reason)，延遲 \(delay)s）")
        let task = Task<URL, Error> {
            try await Task.sleep(for: .seconds(delay))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(item.name, isDirectory: item.isFolder)
            try SampleContent.write(item: item, to: url)
            return url
        }
        inFlight[item.id] = task
        do {
            let url = try await task.value
            inFlight[item.id] = nil
            readyURLs[item.id] = url
            note("下載完成 \(item.name)")
            return url
        } catch {
            inFlight[item.id] = nil
            throw error
        }
    }

    var placeholderURL: URL {
        let url = cacheRoot.appendingPathComponent("載入中….txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? "檔案下載中，請稍候…".write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }
}

/// 依副檔名產生可預覽的樣本內容
enum SampleContent {
    static func write(item: FakeItem, to url: URL) throws {
        if item.isFolder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for child in ["a.md", "b.txt"] {
                let childItem = FakeItem(id: item.id, name: child, size: 0, modified: item.modified, isFolder: false)
                try write(item: childItem, to: url.appendingPathComponent(child))
            }
            let sub = url.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try "nested\n".write(to: sub.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
            return
        }
        switch (item.name as NSString).pathExtension.lowercased() {
        case "md":
            try markdown(item.name).write(to: url, atomically: true, encoding: .utf8)
        case "json":
            try #"{"name": "\#(item.name)", "id": \#(item.id), "nested": {"ok": true}}"#
                .write(to: url, atomically: true, encoding: .utf8)
        case "png":
            try png(text: item.name).write(to: url)
        case "pdf":
            try pdf(text: item.name).write(to: url)
        default:
            try "純文字檔：\(item.name)\n第二行\n".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func markdown(_ title: String) -> String {
        """
        # \(title)

        這是 **Markdown** 樣本，若 QLMarkdown 生效，應看到渲染後的標題、表格與程式碼區塊。

        | 欄位 | 值 |
        |---|---|
        | 主機 | linux-host |
        | 平台 | posix |

        ```swift
        let path = RemotePath.root(.posix)
        ```

        - 項目一
        - 項目二
        """
    }

    static func png(text: String) throws -> Data {
        let size = NSSize(width: 480, height: 320)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            (text as NSString).draw(at: NSPoint(x: 24, y: 150),
                                    withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28),
                                                     .foregroundColor: NSColor.white])
            return true
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    static func pdf(text: String) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.beginPDFPage(nil)
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        ("PDF 樣本：" + text as NSString).draw(at: NSPoint(x: 60, y: 760),
                                             withAttributes: [.font: NSFont.systemFont(ofSize: 24)])
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }
}
