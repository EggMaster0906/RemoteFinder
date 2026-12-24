import RemoteKitCore
import UniformTypeIdentifiers

extension UTType {
    /// App 內部拖曳遠端資料夾用的型別（從檔案清單拖到側邊欄，F19）
    nonisolated static let remoteFinderFolder = UTType(exportedAs: "com.eggmaster.RemoteFinder.remote-folder")
}

/// 目前正在拖曳的遠端資料夾。拖曳只在 App 內部發生，路徑不經剪貼簿傳遞。
@MainActor
enum SidebarDrag {
    static var current: (alias: String, paths: [RemotePath])?
}
