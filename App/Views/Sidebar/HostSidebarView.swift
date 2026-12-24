import RemoteKitCore
import RemoteKitSession
import SwiftUI

/// 側邊欄的選取：主機本身，或主機底下的資料夾（F19）
enum SidebarSelection: Hashable {
    case host(String)
    case folder(String, RemotePath)
}

/// 主機側邊欄（F1、F19）：釘選與全部主機兩組、連線狀態燈號；主機可展開列出常用資料夾（ADR-16）
struct HostSidebarView: View {
    let hosts: HostListModel
    let window: WindowState

    var body: some View {
        List(selection: selection) {
            if !hosts.pinnedAliases.isEmpty {
                Section("釘選") {
                    ForEach(hosts.pinnedAliases, id: \.self) { hostItem($0) }
                }
            }
            Section("主機") {
                ForEach(hosts.otherAliases, id: \.self) { hostItem($0) }
            }
        }
        .overlay {
            if hosts.aliases.isEmpty {
                ContentUnavailableView("沒有主機", systemImage: "server.rack",
                                       description: Text("~/.ssh/config 中沒有可用的 Host"))
            }
        }
        .contextMenu {
            Button("重新載入主機清單") { hosts.reload() }
        }
    }

    /// 反白跟隨目前路徑：與某個資料夾完全相符時反白該資料夾，否則反白主機
    private var selection: Binding<SidebarSelection?> {
        Binding {
            guard let alias = window.tab.selectedAlias else { return nil }
            let current = window.tab.browser(for: alias).currentPath
            if let folder = hosts.folder(matching: current, for: alias) { return .folder(alias, folder.path) }
            return .host(alias)
        } set: { newValue in
            switch newValue {
            case let .host(alias):
                if window.tab.selectedAlias != alias { window.tab.select(alias) }
            case let .folder(alias, path):
                window.tab.open(path, on: alias)
            case nil:
                break
            }
        }
    }

    @ViewBuilder
    private func hostItem(_ alias: String) -> some View {
        let folders = hosts.folders(for: alias)
        if folders.isEmpty {
            hostRow(alias)
        } else {
            DisclosureGroup(isExpanded: Binding(get: { hosts.isExpanded(alias) },
                                                set: { hosts.setExpanded($0, for: alias) })) {
                ForEach(folders) { folderRow($0, alias: alias) }
            } label: {
                hostRow(alias)
            }
        }
    }

    private func hostRow(_ alias: String) -> some View {
        HostRow(alias: alias, platform: hosts.platform(for: alias), state: hosts.state(for: alias))
            .tag(SidebarSelection.host(alias))
            .contextMenu {
                Button("在新標籤頁中打開") {
                    window.coordinator.openTab(window.tab.destination(on: alias), from: window)
                }
                Divider()
                let state = hosts.state(for: alias)
                if state.isConnected {
                    Button("中斷連線") { window.tab.browser(for: alias).disconnect() }
                } else {
                    Button("連線") { window.tab.select(alias) }
                }
                Button(hosts.isPinned(alias) ? "取消釘選" : "釘選") {
                    hosts.setPinned(!hosts.isPinned(alias), for: alias)
                }
                Divider()
                Button("重新載入主機清單") { hosts.reload() }
            }
            // 從檔案清單拖曳資料夾到主機上即加入側邊欄（只接受同一台主機的資料夾）
            .onDrop(of: [.remoteFinderFolder], isTargeted: nil) { _ in
                guard let drag = SidebarDrag.current, drag.alias == alias, !drag.paths.isEmpty else { return false }
                for path in drag.paths { hosts.addFolder(path, for: alias) }
                return true
            }
    }

    private func folderRow(_ folder: SidebarFolder, alias: String) -> some View {
        Label(folder.title, systemImage: folder.kind.symbolName)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(folder.path.displayString)
            .tag(SidebarSelection.folder(alias, folder.path))
            .contextMenu {
                Button("在新標籤頁中打開") { window.openInNewTabs([folder.path], on: alias) }
                if folder.isRemovable {
                    Divider()
                    Button("從側邊欄移除") { hosts.removeFolder(folder, for: alias) }
                }
            }
    }
}

extension SidebarFolder.Kind {
    /// 與 Finder 側邊欄相同的 SF Symbols
    var symbolName: String {
        switch self {
        case .home: "house"
        case .desktop: "menubar.dock.rectangle"
        case .documents: "doc"
        case .downloads: "arrow.down.circle"
        case .custom: "folder"
        }
    }
}

struct HostRow: View {
    let alias: String
    let platform: HostPlatform
    let state: SessionState

    var body: some View {
        Label {
            HStack(spacing: 6) {
                Text(alias)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                SessionStatusIndicator(state: state)
            }
        } icon: {
            Image(systemName: platform.symbolName)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(state.statusText)
    }
}

/// 狀態燈號：以形狀＋顏色＋說明文字表達，不只靠顏色（HIG：accessibility.md）
struct SessionStatusIndicator: View {
    let state: SessionState

    var body: some View {
        Group {
            switch state {
            case .disconnected:
                EmptyView()
            case .connecting, .reconnecting:
                ProgressView().controlSize(.mini)
            case .connected:
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.green)
            case .awaitingTrust:
                Image(systemName: "questionmark.circle.fill")
                    .foregroundStyle(.orange)
            case let .failed(failure):
                Image(systemName: failure.kind == .hostKeyRejected ? "xmark.shield.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(failure.kind == .hostKeyRejected ? .red : .orange)
            }
        }
        .imageScale(.small)
        .help(state.statusText)
    }
}

extension HostPlatform {
    var symbolName: String {
        switch self {
        case .posix: "server.rack"
        case .windows: "pc"
        case .unknown: "network"
        }
    }
}

extension SessionState {
    var statusText: String {
        switch self {
        case .disconnected: "未連線"
        case .connecting: "連線中"
        case .awaitingTrust: "需要確認主機身分"
        case .connected: "已連線"
        case let .reconnecting(attempt): "重新連線中（第 \(attempt) 次）"
        case let .failed(failure): failure.message
        }
    }
}
