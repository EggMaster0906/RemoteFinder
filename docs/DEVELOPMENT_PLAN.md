# RemoteFinder 開發計畫

macOS 原生 SFTP 遠端檔案瀏覽器｜個人工具，不商品化

> **版本：** v1.5（2026-12-17，Phase 5 檔案操作實作）。歷次修訂見 **§10 修訂紀錄**。

---

## 0. 給 Coding Agent 的閱讀指引

1. 先讀完 **§1 定位**、**§7 協作規範**，再開始任何實作。
2. 依 **§5 開發階段** 的順序執行，**一次只做一個 Phase**；每個 Phase 完成驗收標準後停下，回報結果並等待確認。
3. **§9 架構決策紀錄** 中的決策已經過討論定案，若實作上發現需要推翻，必須先停下說明理由，不得自行更換。
4. 標示 🧑 的項目需要使用者本人執行，Agent 應準備好指令與檢查清單後交給使用者。標示 🤖 的遠端操作由 Agent 直接執行，但必須遵守 §7「遠端主機操作規範」。

---

## 1. 專案定位

**一句話定義：** 一個「遠端檔案預覽器，附帶基本檔案管理」的 macOS App。打開就看到 `~/.ssh/config` 裡的所有主機，點進去像 Finder 一樣瀏覽，按空白鍵就能 Quick Look，並能與 Finder 互相拖放檔案。

**核心使用情境（依頻率排序）：**

1. 在外透過 VPN，以原生 SSH 連回自己的 Linux、macOS 或 Windows 主機
2. 找到檔案 → 空白鍵預覽（主要為 Markdown / txt，偶爾 PDF、圖片）
3. 把檔案拖到 Finder 下載
4. 偶爾上傳檔案

**設計原則：** 凡是會拖慢「找到檔案 → 看到內容」這條路徑的功能，一律往後排。

**非目標（明確不做）：**

- 內建終端機（提供「在此開啟終端機」呼叫外部 Terminal 即可，屬 P1）
- Port forwarding、S3 / 雲端儲存
- Finder File Provider 擴充（讓遠端主機出現在 Finder 側邊欄）
- 同步式網路檔案系統語意（使用者已在 Samba 上驗證其存檔卡頓問題）
- 密碼登入、有 passphrase 的私鑰、ssh-agent 整合
- App Store 上架、Sandbox、跨平台、公證（notarization）

---

## 2. 技術選型與限制

| 項目 | 決定 | 備註 |
|---|---|---|
| 語言 | Swift 6（strict concurrency） | 若 Citadel 造成大量並行警告，可在該 target 降為 Swift 5 mode，需記錄理由 |
| UI | SwiftUI 為外殼；檔案清單、Quick Look、拖放視需要以 AppKit 橋接 | 見 §8 風險 R2、R3 |
| 最低系統 | **macOS 26** | 開發機與使用機皆為 macOS 27；不需寫 macOS 26 以下的 `#available` 分支 |
| SSH / SFTP | [Citadel](https://github.com/orlandos-nl/Citadel)，**鎖定 `exact: "0.12.0"`** | 包在 `SFTPTransport` protocol 之後，保留替換彈性；理由見 ADR-2 |
| 協定 | **只使用 SFTP**，不實作 SCP 協定 | 也不透過 exec 執行遠端 shell 指令（Windows 主機不相容） |
| 設定解析 | 掃描 `~/.ssh/config` 取得 alias，連線時呼叫 `ssh -G <alias>` 取得解析後設定 | 不自行實作完整 config parser |
| 認證 | 僅支援**無 passphrase 的私鑰檔**（ed25519） | 私鑰路徑一律由 `ssh -G` 的 `identityfile` 取得，**不得寫死 `~/.ssh/id_ed25519`** |
| Host key | 讀取 `~/.ssh/known_hosts` 比對＋App 自有信任清單 | **App 永不寫入 `~/.ssh/`** |
| Sandbox | **關閉** | 需讀取 `~/.ssh/`、執行 `/usr/bin/ssh`、`/usr/bin/ssh-keygen` |
| 簽章 / 發佈 | Ad-hoc（Sign to Run Locally），以 DMG 發佈到使用機 | 見 ADR-12 |
| Bundle ID | `com.eggmaster.RemoteFinder` | `os.Logger` subsystem 亦使用此值 |
| Xcode 專案 | **XcodeGen**：`project.yml` 為唯一來源，`.xcodeproj` 為產生物、不進版控 | 見 ADR-11 |
| 測試框架 | **Swift Testing**（`@Test`、`#expect`），不混用 XCTest | |
| 相依套件 | 僅 Citadel（及其傳遞相依） | 新增任何套件前必須先詢問；開發工具（XcodeGen 等）不在此限，但同樣需先詢問 |

### 開發與使用環境

| 機器 | 角色 | 系統 |
|---|---|---|
| 開發機（本機） | 開發、建置、測試、執行 spike | macOS 27，arm64，Xcode 27.3，Swift 6.3 |
| MacBook Air | 實際使用 App 的機器 | macOS 27（與開發機相同） |

開發機上的工具：Xcode（`xcode-select` 指向 `/Applications/Xcode.app`）、Homebrew、git、gh、XcodeGen、OrbStack（提供 `docker` CLI）、QLMarkdown。

### 目標主機

| 代稱 | 系統 | 備註 |
|---|---|---|
| `linux-host` | Ubuntu | 主要開發與真實主機驗證對象；🤖 可由 Agent 直接驗證 |
| `windows-host` | Windows（Win32-OpenSSH） | 路徑為 `/C:/...` 形式；`known_hosts` 中同時有 ed25519 / rsa / ecdsa 三種 host key；🤖 可由 Agent 直接驗證 |
| （未設定） | macOS | 使用者日後自行加入 alias |

本文件與測試中的主機名稱、帳號與 IP 皆為代稱或範例值；真實 alias 只記在不進版控的 `CLAUDE.md`。整合測試一律使用 Docker sshd。

---

## 3. 架構設計

### 3.1 分層

```
┌──────────────────────── App target（SwiftUI）────────────────────────┐
│  NavigationSplitView                                                 │
│   ├─ HostSidebarView          主機清單、連線狀態燈號                  │
│   ├─ FileBrowserView          工具列、麵包屑、FileListView（可 AppKit）│
│   └─ TransferPanelView        傳輸佇列                                │
│  QuickLookCoordinator（QLPreviewPanel）、DragOutProvider（file promise）│
└───────────────────────────────┬──────────────────────────────────────┘
                                │ @Observable ViewModels（@MainActor）
┌───────────────────────────────▼──────────── RemoteKit（Swift Package）┐
│  HostCatalog          alias 掃描 + ssh -G 解析 → HostProfile          │
│  HostKeyVerifier      known_hosts 比對 + App 信任清單 + TOFU 回呼     │
│  SessionManager       actor；每台主機一個 Session；狀態機、重連、keepalive│
│  TransferEngine       actor；佇列、優先權、並行上限、取消、進度         │
│  PreviewCache         $TMPDIR 快取、快取鍵、LRU、唯讀副本              │
│  SFTPClient           高階操作（list / stat / read / write / ...）     │
│    └─ protocol SFTPTransport                                          │
│         ├─ CitadelTransport        ← MVP                              │
│         └─ (OpenSSHProcessTransport ← 備案，見 §9 ADR-3)              │
│  RemotePath / RemoteItem / HostPlatform   值型別、純邏輯               │
└───────────────────────────────────────────────────────────────────────┘
```

**原則：** 所有可測試的邏輯放在 `RemoteKit`，App target 保持薄。Agent 可以用 `swift test` 驗證絕大部分功能，不需要啟動 UI。

### 3.2 專案目錄

```
RemoteFinder/
├─ project.yml                  # XcodeGen 設定（唯一來源）
├─ RemoteFinder.xcodeproj       # 由 `xcodegen generate` 產生，不進版控
├─ App/                         # SwiftUI App target
│  ├─ RemoteFinderApp.swift
│  ├─ Views/ (Sidebar, Browser, Transfer, Dialogs)
│  ├─ AppKitBridges/ (FileListTableView, QuickLookCoordinator, DragOutProvider)
│  └─ ViewModels/
├─ Spikes/
│  └─ RemoteFinderSpike/        # Phase 0 S2/S3 丟棄式 App；保留作參考，不再維護
├─ Packages/RemoteKit/
│  ├─ Package.swift             # swift-tools-version 6.x，platforms: .macOS(.v26)
│  ├─ Package.resolved          # 進版控，鎖定 Citadel 與傳遞相依的 commit
│  ├─ Sources/
│  │  ├─ RemoteKitCore/        # RemotePath, RemoteItem, HostPlatform, errors
│  │  ├─ RemoteKitSSH/         # HostCatalog, HostKeyVerifier, SFTPTransport, CitadelTransport
│  │  ├─ RemoteKitSession/     # SessionManager, SFTPClient
│  │  ├─ RemoteKitTransfer/    # TransferEngine, PreviewCache
│  │  └─ spike-cli/            # Phase 0 S1 用的可執行 target
│  └─ Tests/
│     ├─ RemoteKitCoreTests/
│     ├─ RemoteKitSSHTests/
│     └─ IntegrationTests/     # 需 Docker sshd，RUN_INTEGRATION=1 才啟用
├─ docker/
│  ├─ compose.yaml             # sshd 容器，映像鎖定版本 tag，只綁 127.0.0.1:2222
│  ├─ setup.sh                 # 首次執行時產生測試 client key 與固定 host key
│  └─ keys/                    # 產生的金鑰；私鑰不進版控
├─ scripts/
│  └─ make-dmg.sh              # 建置 ad-hoc 簽章的 App 並打包成 DMG
├─ build/                      # 建置產物，不進版控
├─ docs/
│  ├─ DEVELOPMENT_PLAN.md      # 本文件
│  └─ ADR/                     # 新增的架構決策與 spike 結論
└─ CLAUDE.md / AGENTS.md       # Agent 規範（AGENTS.md 為指向 CLAUDE.md 的 symlink；兩者皆不進版控）
```

### 3.3 核心型別（Phase 1 已實作；細節見 `Packages/RemoteKit/Sources/RemoteKitCore/`）

```swift
enum HostPlatform: Sendable { case posix, windows, unknown }

/// 遠端路徑。禁止在任何地方以 String 拼接遠端路徑。
struct RemotePath: Hashable, Sendable {
    let platform: HostPlatform
    let components: [RemoteName]      // 不含根
    var isRoot: Bool
    func appending(_ name: RemoteName) -> RemotePath
    var parent: RemotePath?
    var sftpBytes: Data               // 送給伺服器的原始 bytes，Windows 為 "/C:/Users/..."，只有磁碟時為 "/C:/"
    var sftpString: String?           // sftpBytes 的嚴格 UTF-8 解碼；含非 UTF-8 成分時為 nil，transport 必須拒絕送出
    var displayString: String         // POSIX 為 "/home/u"；Windows 為 "C:\Users\admin"
    init(sftpString:platform:) throws // 解析伺服器回傳的絕對路徑（處理 . 與 ..）
    init(userInput:platform:) throws  // F4「前往路徑」；Windows 接受 C:\Users、C:/Users
    static var currentDirectory: RemotePath  // 代表 "."，僅供首次 realpath 偵測平台（platform 為 .unknown）
}

/// 檔名以原始 bytes 保存，顯示時才解碼（相容非 UTF-8 檔名，如 Big5）
/// 身分、去重、路徑鍵一律以 raw 比較（Swift String 會把 NFC／NFD 視為相等）
struct RemoteName: Hashable, Sendable {
    let raw: Data
    var display: String               // UTF-8 解碼失敗時以替代字元或 CP950 嘗試
}

struct RemoteItem: Identifiable, Sendable {
    let path: RemotePath              // id
    var name: RemoteName? { path.lastComponent }
    let kind: Kind                    // file, directory, symlink, other
    let size: UInt64?
    let modified: Date?
    let permissions: UInt32?          // Windows 主機 UI 不顯示
    enum Kind: Sendable { case file, directory, symlink, other }
}

struct HostProfile: Identifiable, Sendable {
    let alias: String                 // id
    var hostname: String
    var user: String
    var port: Int
    var identityFiles: [URL]          // 已過濾為實際存在的檔案
    var knownHostsFiles: [URL]        // ssh -G 的 userknownhostsfile，已過濾為實際存在的檔案（唯讀）
    var platform: HostPlatform        // 首次連線後偵測
}

/// 目錄列表的一筆結果。名稱無法無損取得原始 bytes 時（Citadel 以 U+FFFD 替換非 UTF-8 bytes），
/// 只保留顯示名稱，UI 顯示但停用所有操作。日後換成自寫 SFTP codec 時一律回傳 .item。
enum RemoteDirectoryEntry: Sendable {
    case item(RemoteItem)
    case nameUnavailable(displayName: String)
}

protocol SFTPTransport: Sendable {
    func connect(_ profile: HostProfile, verifier: HostKeyVerifier) async throws
    func disconnect() async
    func realpath(_ path: RemotePath) async throws -> RemotePath
    func listDirectory(_ path: RemotePath) async throws -> [RemoteDirectoryEntry]
    func stat(_ path: RemotePath) async throws -> RemoteItem
    func read(_ path: RemotePath, offset: UInt64, length: UInt32) async throws -> Data
    func download(_ path: RemotePath, to local: URL,
                  progress: @Sendable (UInt64) -> Void) async throws   // 內部以有上限的並行 read 實作（ADR-14）
    func upload(_ local: URL, to path: RemotePath,
                progress: @Sendable (UInt64) -> Void) async throws
    func makeDirectory(_ path: RemotePath) async throws
    func rename(_ from: RemotePath, to: RemotePath) async throws
    func removeFile(_ path: RemotePath) async throws
    func removeDirectory(_ path: RemotePath) async throws
}
```

### 3.4 關鍵機制

**主機解析流程**

1. 掃描 `~/.ssh/config`（含 `Include` 的檔案）中的 `Host` 行，取出**不含萬用字元**（`*`、`?`、`!`）的 alias 作為側邊欄清單。
2. 連線時執行 `/usr/bin/ssh -G <alias>`，解析 `hostname`、`user`、`port`、`identityfile`。
3. `identityfile` 可能列出 OpenSSH 預設的多個路徑（含不存在的檔案），需展開 `~` 並過濾出實際存在者，依序嘗試。
4. `ssh -G` 失敗時顯示錯誤，不要 fallback 到自行解析。

**Host key 驗證**

1. 以 `ssh-keygen -F <hostname>`（非 22 port 時為 `-F "[hostname]:port"`）查詢 `ssh -G` 給出的 `userknownhostsfile`（預設即 `~/.ssh/known_hosts`），支援雜湊過的項目。查詢在連線前完成，NIO event loop 上的驗證只做記憶體內比對。
2. 再查 App 自有信任清單（`~/Library/Application Support/RemoteFinder/known_hosts`）。
3. 判定規則（以伺服器實際提出的 host key 類型為準）：

   | 情況 | 判定 | 行為 |
   |---|---|---|
   | 找到同類型、內容相同的 key | 已知 | 直接連線 |
   | 找到同類型、內容不同的 key | **不符** | **拒絕連線**並顯示明顯警告，不提供「仍要連線」按鈕 |
   | 只找到其他類型的 key | 未知（附警告） | 同 OpenSSH：顯示指紋確認，並註明「此主機已有其他類型的已知金鑰」 |
   | 完全沒有紀錄 | 未知 | 透過 UI 回呼顯示指紋（SHA256，格式同 OpenSSH），確認後寫入 App 自有清單 |

4. **嚴禁**在正式程式路徑使用 Citadel 的「接受任何 host key」設定。

**平台偵測**

首次連線時呼叫 `realpath(.currentDirectory)`（即 SFTP `REALPATH "."`）：結果符合 `^/[A-Za-z]:(/|$)` 視為 `.windows`，否則 `.posix`（Phase 0 實測 Win32-OpenSSH 對 `/C:` 回傳 `/C:/`，正規式需涵蓋結尾無斜線的情況）。Windows 主機列出 `/` 會回傳所有存在的磁碟（例如 `C:`）。結果寫回 `HostProfile` 並持久化。

**Session 狀態機**

```
disconnected → connecting → connected ⇄ reconnecting → failed
                    ↓ (host key 未確認)
              awaitingTrust
```

- keepalive 定期送出（例如 30 秒一次輕量 `stat`），偵測斷線後自動重連（指數退避，最多 5 次）。
- 重連成功後回到原本路徑並重新整理列表。
- 瀏覽與傳輸可共用同一 Session 的 SFTP 通道；若 Citadel 單通道在並行傳輸時效能不足，再改為每項傳輸開獨立通道。

**PreviewCache**

- 位置：`FileManager.default.temporaryDirectory/RemoteFinder/cache/`（每位使用者獨立，**不使用 `/tmp`**）
- 路徑：`<sha256(alias + sftpPath)>/<原始檔名>`，**必須保留原始副檔名**，Quick Look（含 QLMarkdown）依此判斷類型
- 有效性：metadata 記錄遠端 `mtime + size`，不一致即重新下載
- 檔案權限設為 `0444`（唯讀），避免使用者誤以為修改會回存
- 容量上限 2 GB，LRU 淘汰；提供「清除快取」選單項目

**側邊欄快速連結（F19、ADR-16）**

- 側邊欄保留「釘選」「主機」兩區；每台主機列可展開（`List` 的階層列），底下依序為：家目錄、桌面、文件、下載（只列出存在者）、使用者加入的資料夾。
- 常用資料夾的偵測只用讀取類操作，在每次連線成功後於背景執行：
  - POSIX：讀取 `~/.config/user-dirs.dirs`（XDG）取得 `XDG_DESKTOP_DIR`、`XDG_DOCUMENTS_DIR`、`XDG_DOWNLOAD_DIR`（例如中文 Ubuntu 的 `~/桌面`、`~/下載`）；檔案不存在或沒有該鍵時，改用 `~/Desktop`、`~/Documents`、`~/Downloads`。macOS 主機同樣適用英文名稱。
  - Windows：`<家目錄>\Desktop`、`Documents`、`Downloads`；若被 OneDrive 重新導向（`<家目錄>\OneDrive\Desktop` 等）則改用該位置。
  - 每個候選位置以 `stat` 確認為資料夾才列出；側邊欄名稱固定顯示為「桌面」「文件」「下載」，實際路徑放在說明文字（tooltip）。
- 偵測結果與使用者加入的資料夾以 alias 為鍵持久化於 `~/Library/Application Support/RemoteFinder/sidebar.json`；路徑以 `RemotePath` 的 SFTP bytes 保存。
- 加入資料夾：在檔案清單的資料夾上按右鍵「加入側邊欄」（⌃⌘T，同 Finder），或把資料夾拖到側邊欄的主機上；移除：側邊欄項目右鍵「從側邊欄移除」。自動偵測的項目也可移除（記住不再顯示）；家目錄固定顯示。
- 點選項目：未連線時先連線（含指紋確認流程），成功後進入該資料夾；資料夾已不存在時以橫幅提示並停在家目錄。
- 反白：側邊欄選取跟隨目前路徑，完全相符的項目反白；不相符時反白主機列。
- 展開狀態持久化；從未連線過的主機沒有可展開的項目。

**TransferEngine**

- 並行上限預設 3；Quick Look 另有 1 個保留名額（一般名額被大檔下載佔滿時，預覽仍可立即開始；見 ADR-0007）
- 優先權：使用者明確操作（下載、上傳）> Quick Look 立即需求 > 選取預取（下載佇列與預覽共用同一個排程器）
- 選取預取：選取單一檔案且大小 ≤ 10 MB 時於背景下載；選取改變即取消未完成的預取
- 每項傳輸有 `AsyncStream` 進度，可取消；取消時刪除不完整的本機檔案
- 下載先寫入暫存檔，完成後再 atomic move 至目的地；目的地已有同名項目時改名（「名稱 2」），不覆寫
- 資料夾整個算一項傳輸：先列出全部內容計算總量，再以有上限的並行逐檔下載；無法下載的項目略過並列出原因
- 傳輸中斷標記失敗、不自動重試；手動重試時若主機正在重連，等重連完成再開始

---

## 4. 功能規格與驗收標準

### P0（MVP 必要）

| ID | 功能 | 驗收標準 |
|---|---|---|
| F1 | 主機側邊欄 | 啟動後自動列出 `~/.ssh/config` 所有 alias；顯示連線狀態燈號；可釘選常用主機；設定檔變更後可手動重新載入 |
| F2 | 連線與信任 | 首次連線顯示指紋確認；已知主機直接連線；金鑰不符時拒絕並警告；只有其他類型金鑰時顯示確認並附警告 |
| F3 | 目錄瀏覽 | 表格欄位：名稱、大小、修改時間、種類、權限（Windows 隱藏）；可依欄位排序；資料夾優先 |
| F4 | 導航 | 雙擊進入資料夾；⌘↑ 上一層；⌘[ / ⌘] 上一頁 / 下一頁；麵包屑可點擊；⌘⇧G 前往路徑；⌘⇧. 切換隱藏檔；⌘R 重新整理 |
| F5 | Windows 磁碟切換 | Windows 主機的工具列提供磁碟選單（預設 C，可手動輸入其他磁碟代號），切換到 `/D:/` 等路徑 |
| F6 | Quick Look | 空白鍵開關 `QLPreviewPanel`；面板開啟時上下鍵移動選取，預覽同步切換；檔案未下載完成時面板顯示載入狀態；`.md` 檔能套用使用者已安裝的 QLMarkdown |
| F7 | 選取預取 | 選取 ≤ 10 MB 的檔案時背景預取；選取移開即取消；第二次預覽同一未變更檔案為即時開啟 |
| F8 | 雙擊開啟檔案 | 下載至快取（唯讀）並以 `NSWorkspace` 交給預設 App 開啟 |
| F9 | 拖出下載 | 從清單拖曳檔案或資料夾到 Finder，以 file promise 下載到放開的位置；資料夾遞迴下載 |
| F10 | 傳輸佇列 | 可展開的傳輸面板；顯示進度、速度、剩餘項目；可取消單項或全部；失敗項目可重試 |
| F11 | 錯誤呈現 | 權限不足、路徑不存在、斷線等錯誤以非阻斷方式顯示，App 不得卡死 |
| F12 | 斷線重連 | 網路中斷恢復後自動重連並回到原路徑；傳輸中斷的項目標記失敗，可手動重試 |

### P1（MVP 後第一批）

| ID | 功能 | 驗收標準 |
|---|---|---|
| F13 | 拖入上傳 | 從 Finder 拖入檔案或資料夾上傳到目前目錄；同名時詢問「取代 / 略過 / 保留兩者」 |
| F14 | 新增資料夾 | ⌘⇧N |
| F15 | 重新命名 | Enter 進入行內編輯；Windows 主機需處理僅大小寫不同的改名 |
| F16 | 刪除 | ⌘⌫，必須確認對話框（遠端刪除無法復原）；資料夾遞迴刪除 |
| F17 | 複製遠端路徑 | 右鍵選單複製 `alias:/path` 或純路徑 |
| F18 | 在此開啟終端機 | 開啟已安裝的 Ghostty 或 macOS「終端機」，並執行 `ssh -t <alias> "cd '<path>' && exec $SHELL -l"`（Windows 主機改為開啟後提示路徑） |

### MVP 期間新增

| ID | 功能 | 驗收標準 |
|---|---|---|
| F19 | 側邊欄快速連結 | 主機列可展開，底下列出家目錄與存在的桌面、文件、下載（依各主機實際位置偵測），以及使用者加入的資料夾；尚未連線時也顯示上次偵測的結果；點選時自動連線並進入該資料夾；目前所在的資料夾在側邊欄反白；加入、移除的資料夾在重新開啟 App 後保留 |

### 延後（v1.1 以後）

- 編輯並回傳：本機編輯 → FSEvents 監看 → 非同步上傳，上傳前比對遠端 mtime/size，不一致則提示衝突
- 內建文字預覽（若遇到 CP950 亂碼問題才做）
- 特殊預覽（壓縮檔內容、log 檔尾等），透過 `PreviewProvider` 擴充，基於 `read(offset:length:)`
- 續傳、搜尋、圖示檢視

---

## 5. 開發階段與里程碑

每個 Phase 的結束條件是「驗收清單全部打勾＋`swift test` 通過」。完成後 Agent 停下回報。

### Phase 0：技術驗證（Spike）

目標：用最低成本確認三個最高風險點，決定是否需要啟動備案。

- [x] **S0｜專案骨架**
  - [x] `Packages/RemoteKit/Package.swift`（Swift 6、macOS 26、Citadel `exact: "0.12.0"`），`Package.resolved` 進版控
  - [x] `docker/`：`compose.yaml`＋`setup.sh`（見 §6）；`docker compose up` 後可用測試金鑰登入
  - [x] `project.yml` 含 `RemoteFinderSpike` target；`xcodegen generate` 可成功產生專案
- [x] **S1｜Citadel 相容性**（`spike-cli` executable target）
  - [x] 確認 Citadel 0.12.0 能在 Swift 6.3 / Xcode 27 下編譯；若不行，停下討論改用 0.12.1 或 ADR-3
  - [x] CLI 介面為 `spike-cli <alias> [指令]`：以 `ssh -G <alias>` 取得 hostname / user / port / identityfile，**不寫死金鑰路徑**
  - [x] 連 Docker sshd：`realpath(".")` → `listDirectory` → 下載一個檔案 → 上傳一個檔案
  - [x] 🤖 `spike-cli linux-host`：`realpath`、`list`、下載一個檔案；上傳只寫到 `/tmp/remotefinder-spike/`
  - [x] 🤖 `spike-cli windows-host`（Windows）：確認 `realpath(".")` 格式、`/` 的列表行為、`/D:/` 是否可存取；上傳只寫到 `/C:/Users/admin/AppData/Local/Temp/remotefinder-spike/`
  - [x] 🤖 以 `windows-host` 驗證 host key 類型協商：Citadel 實際提出的類型，以及 §3.4 判定規則是否可實作
  - [x] 記錄 Citadel 讀取 OpenSSH 格式 ed25519 私鑰的正確 API
  - **停損點：** Windows 連線問題一天內無法解決 → 停下回報，討論是否改採 ADR-3 備案
- [x] **S2｜QLPreviewPanel 連動**（`Spikes/RemoteFinderSpike`）
  - [x] 假資料清單＋空白鍵開關面板
  - [x] 面板開啟時上下鍵切換選取，預覽跟著更新
  - [x] 預覽項目的 URL 延遲 1–2 秒才就緒時，面板行為正常
  - [x] 放一個 `.md` 檔，確認 QLMarkdown 會被套用
- [x] **S3｜拖出 file promise 與清單元件選型**（同一個 spike App）
  - [x] Spike App 內並排兩種清單實作：SwiftUI `Table` 與 `NSTableView` 包裝
  - [x] 從清單拖到 Finder，放開後才觸發（模擬）下載並寫入目的地
  - [x] 兩種實作各以 10,000 筆假資料測試捲動流暢度（提前驗證 R3）
  - [x] 結論：正式 App 採用哪一種清單元件 → `NSTableView` 包裝（ADR-15）
- **產出：** `docs/ADR/` 新增 spike 結論（各 S 的結果、採用的 API、遇到的坑）；`spike-cli` 在遠端主機建立的暫存資料夾由使用者確認後清除（✅ 2026-12-16 已清除）

### Phase 1：RemoteKit 核心

- [x] `RemotePath`、`RemoteName`、`RemoteItem`、`HostPlatform`，含完整單元測試（POSIX / Windows 路徑、根目錄、parent、非 UTF-8 檔名）
- [x] `HostCatalog`：alias 掃描（含 `Include`、排除萬用字元）＋`ssh -G` 解析＋IdentityFile 過濾；以 fixture 設定檔測試
- [x] `HostKeyVerifier`：`ssh-keygen -F` 查詢、App 信任清單讀寫、指紋格式；測試涵蓋已知 / 未知 / 不符 / **僅有其他類型**
- [x] `SFTPTransport` protocol＋`CitadelTransport` 實作（依 ADR-14：U+FFFD 名稱回傳 `.nameUnavailable`、送出前嚴格驗證 UTF-8、`listDirectory` 前先自行 realpath 並處理目錄 handle 未關閉、`download` 用並行 read）
- [x] `SessionManager`：狀態機、平台偵測、keepalive、重連；以 mock transport 測試狀態轉換
- [x] 整合測試：對 Docker sshd 跑 list / stat / read / download / upload / mkdir / rename / remove
- **驗收：** `swift test` 通過；整合測試在 `RUN_INTEGRATION=1` 時通過

### Phase 2：App 外殼與瀏覽（F1–F5、F11）

- [x] `project.yml` 加入 `RemoteFinder` App target（Bundle ID `com.eggmaster.RemoteFinder`、macOS 26、Sandbox 關閉、ad-hoc 簽章）
- [x] `NavigationSplitView` 骨架、主機側邊欄、連線狀態
- [x] 指紋確認對話框（含「僅有其他類型金鑰」的警告文字）
- [x] 檔案清單（依 S3 結論採 `NSTableView` 包裝，見 ADR-15）、排序、資料夾優先
- [x] 導航：麵包屑、上一頁 / 下一頁、上一層、前往路徑、隱藏檔切換、重新整理
- [x] Windows：隱藏權限欄、磁碟切換選單
- [x] 錯誤呈現（非阻斷）
- [x] `scripts/make-dmg.sh`：`xcodebuild archive` → ad-hoc 簽章 → `build/RemoteFinder-<版本>.dmg`（含 `/Applications` 捷徑）
- **驗收：** 🧑 使用者在 MacBook Air 安裝 DMG，可在 `linux-host` 與 `windows-host` 上完成瀏覽；10,000 筆項目的目錄捲動無明顯卡頓
- ✅ 2026-12-17 使用者驗收通過。回饋：清單列太密，改為接近使用者 Finder 列表的尺寸（於 Phase 3 期間處理，見 ADR-0005）

### Phase 3：預覽與開啟（F6–F8）

- [x] `PreviewCache`：路徑規則、metadata、0444、LRU、清除快取
- [x] `QuickLookCoordinator`：空白鍵、上下鍵連動、載入中狀態
- [x] 選取預取＋取消
- [x] 雙擊以預設 App 開啟
- **驗收：** 對 VPN 遠端主機，選取一個 Markdown 檔後按空白鍵，預覽在 1 秒內出現（預取已完成時）；遠端檔案修改後再次預覽會取得新版
- ✅ 2026-12-17 使用者驗收通過

### Phase 3.5：側邊欄快速連結（F19；使用者決定排在 Phase 4 之前）

- [x] `SidebarFolders`（RemoteKit）：常用資料夾偵測（XDG、Windows／OneDrive）、使用者資料夾、持久化；以 mock transport 測試
- [x] 側邊欄階層列：展開／收合、點選即連線並進入、反白跟隨目前路徑
- [x] 加入／移除：右鍵選單、⌃⌘T、拖曳資料夾到主機
- **驗收：** 🧑 `linux-host` 與 `windows-host` 展開後顯示正確的家目錄、桌面、文件、下載；加入的資料夾重新開啟 App 後仍在；從未連線的狀態點選資料夾可直接進入
- ✅ 2026-12-17 使用者驗收通過

### Phase 4：傳輸（F9、F10、F12）

- [x] `TransferEngine`：佇列、優先權、並行上限、取消、atomic move
- [x] 拖出到 Finder（file promise），支援資料夾遞迴
- [x] 傳輸面板 UI
- [x] 斷線時傳輸標記失敗、可重試
- **驗收：** 下載 500 MB 檔案的速度不低於系統 `sftp` 指令的 70%（🧑 使用者於外部網路實測）；傳輸中拔網路，App 不當機、恢復後可重試
- ✅ 2026-12-17 使用者驗收通過

### Phase 5：P1 檔案操作（F13–F18）

- [x] 拖入上傳＋衝突處理
- [x] 新增資料夾、重新命名、刪除（含確認）
- [x] 複製路徑、在此開啟終端機
- **驗收：** 🧑 在 MacBook Air 安裝 0.5.0，於 `linux-host` 與 `windows-host` 驗證所有操作。檢查清單見 [ADR-0008](ADR/0008-phase5-notes.md)。
- ✅ 2026-12-17 使用者在 MacBook Air 上以 0.5.0 驗收 `linux-host` 與 `windows-host`，兩台主機的 F13–F18 均通過。
- 0.5.1 的「在此開啟終端機」優先使用已安裝的 Ghostty，其餘情況使用 macOS「終端機」。
- ✅ 2026-12-17 使用者在 MacBook Air 上以 0.5.1 驗收，確認 `linux-host` 與 `windows-host` 都能從右鍵選單正常開啟 Ghostty。

### Phase 6：強化與日常使用

- [x] 邊緣情況：symlink、無權限資料夾、空資料夾、超長檔名、非 UTF-8 檔名、超大目錄
  - 較晚收到的符號連結查詢結果不會蓋掉後續導航。遞迴下載遇到失效、循環及指向資料夾的子項連結時，會略過並回報原因。
  - Docker 整合測試涵蓋無權限及空資料夾、255 位元組檔名同名時的上下載，以及顯示相同但各自停用的不可解碼檔名。長檔名保留兩者時，優先縮短主檔名以保留副檔名與編號。
  - Docker 的 10,000 筆目錄從發出請求到排序完成約 0.15 秒，依權限排序約 0.07 秒。
- [x] 記憶體與連線洩漏檢查（長時間開啟、多主機切換）
  - SSH 握手期間由傳輸層持有 TCP 通道，手動斷線、握手逾時或驗證失敗時會關閉。家目錄解析失敗也會關閉連線，舊請求的錯誤不會觸發新連線重連。
  - 瀏覽與傳輸面板模型一併結束背景觀察。Quick Look 會釋放已離開選取的項目，預覽副本直接查詢磁碟快取。暫存 App 驗證連續切換選取 12 次，前一筆預覽都已釋放。
  - 使用同一本機 Docker sshd 的三個 alias，以 macOS Debug App 切換主機 180 次，包含兩次斷線後重連。接著閒置五分鐘，後段 RSS 約 146 MiB。三條 TCP 連線在全部斷線後歸零，macOS `leaks` 回報零筆洩漏。
  - 174 項單元測試、31 項 Docker 整合測試、兩項另外執行的 Docker 網路停滯測試及 macOS App 建置均通過。
- [ ] 🧑 使用者在 MacBook Air 上日常使用一週，蒐集問題清單
  - **P0（2026-12-24，0.5.1）：** 把遠端檔案拖到 Vorssaint 暫存架時 App 當機。接收端使用 `NSFilePromiseReceiver` 時，系統會從 file coordination 的背景 queue 呼叫 `operationQueue(for:)`，而 `DragOutProvider` 以 `MainActor.assumeIsolated` 讀取 queue。
    - [x] 0.5.2 將 queue 改為 `nonisolated` 並直接回傳。以正式的 `DragOutProvider.swift` 從背景 queue 呼叫，修正前以 SIGTRAP 結束，修正後正常。
    - [x] 🧑 以 0.5.2 拖放單檔與資料夾到 Vorssaint 暫存架，並確認拖到 Finder 仍正常（2026-12-24 使用者驗收通過）
- **驗收：** 問題清單中的 P0 等級問題全部修復

---

## 6. 測試策略

| 層級 | 工具 | 範圍 | 執行方式 |
|---|---|---|---|
| 單元測試 | Swift Testing | RemotePath、HostCatalog（fixture）、HostKeyVerifier、PreviewCache 規則、TransferEngine 排程（mock） | `swift test`，每次提交前必跑 |
| 整合測試 | OrbStack 上的 Docker sshd＋測試專用 ed25519 金鑰 | 真實 SFTP 操作、host key 驗證、斷線重連 | `RUN_INTEGRATION=1 swift test` |
| 真實主機驗證 | 🤖 `spike-cli`（Phase 0）／App（Phase 2 起） | `linux-host`、`windows-host` 的路徑、磁碟、權限欄 | 遵守 §7「遠端主機操作規範」 |
| UI 驗證 | 🧑 手動 | Quick Look 連動、拖放、鍵盤操作 | 每個 Phase 結束時由使用者驗收 |

**整合測試開關：** 以 Swift Testing trait 控制，例如 `@Suite(.enabled(if: ProcessInfo.processInfo.environment["RUN_INTEGRATION"] == "1"))`。

**Docker sshd 規則：**

- 由 `docker/setup.sh` 在首次執行時產生測試用 client key 與**固定的** server host key，放在 `docker/keys/`；**私鑰不進版控**。
- 單元測試 fixture（例如 `known_hosts` 範例）只 commit 公鑰。
- 容器映像鎖定特定版本 tag，不使用 `latest`；只綁定 `127.0.0.1:2222`。
- 整合測試透過明確參數使用 `docker/keys/` 中的測試 known_hosts，走真實的 `HostKeyVerifier` 路徑，**不使用「接受任何 host key」**。

**不得使用使用者真實的 `~/.ssh` 內容作為測試 fixture。** 單元測試中需要 `~/.ssh` 路徑的元件（HostCatalog、HostKeyVerifier）必須可注入路徑。

---

## 7. Coding Agent 協作規範

> 本節同步於專案根目錄的 `CLAUDE.md`（`AGENTS.md` 為其 symlink）。

### 工作流程

- 一次只做一個 Phase；Phase 內的任務按清單順序進行，每完成一項就勾選本文件的核取方塊並 commit
- Commit 訊息為英文，格式：`[Phase N] 動詞 + 內容`，例如 `[Phase 1] Add RemotePath windows drive parsing`
- 公開版以單一 commit 為起點，採 MIT 授權；公開前的開發歷史只保留在私有儲存庫，不得推送到公開儲存庫。`CLAUDE.md`、`AGENTS.md` 不進版控
- Phase 完成後停下，回報：完成項目、測試結果、偏離計畫之處、需要使用者執行的 🧑 項目
- 遇到需要推翻 §9 決策、新增相依套件或開發工具、或修改公開型別語意時，**先停下詢問**
- 文件一律使用台灣繁體中文

### 安全紅線（不可違反）

- 正式程式路徑**禁止**接受任意 host key
- **禁止**寫入、修改、刪除 `~/.ssh/` 下的任何檔案
- **禁止**在 log、錯誤訊息、crash 報告中輸出私鑰內容或其路徑以外的金鑰資訊
- 遠端刪除操作必須經過使用者確認
- 不得透過 SSH exec 在遠端執行 shell 指令（F18 的「開啟終端機」除外，它由使用者的 Terminal 執行）

### 遠端主機操作規範（🤖 項目）

- 對 `linux-host`、`windows-host` 只做讀取類操作（`realpath`、`list`、`stat`、`read`、下載）
- 寫入只限以下暫存資料夾，且只寫入 Agent 自己建立的檔案：
  - `linux-host`：`/tmp/remotefinder-spike/`
  - `windows-host`：`/C:/Users/admin/AppData/Local/Temp/remotefinder-spike/`
- 不刪除暫存資料夾以外的任何東西；暫存資料夾的清除需經使用者確認
- 下載的檔案放在專案外的暫存位置，不進版控

### 程式碼規範

- 所有遠端路徑使用 `RemotePath`，禁止字串拼接
- 檔名以 `RemoteName`（bytes）保存
- 並行一律使用 Swift Concurrency（actor / async-await）；UI 狀態在 `@MainActor`；不混用 `DispatchQueue`
- 邏輯放 `RemoteKit`，App target 只做 UI 與 AppKit 橋接
- 每個新功能附單元測試（Swift Testing）；`swift test` 必須通過才能 commit
- 日誌使用 `os.Logger`，subsystem 為 `com.eggmaster.RemoteFinder`，category 依模組區分
- 錯誤型別使用具體 enum，並提供使用者可讀的 `localizedDescription`（繁體中文）
- 只修改 `project.yml`，不手動編輯 `.xcodeproj`；修改後執行 `xcodegen generate`

---

## 8. 風險與待驗證事項

| ID | 風險 | 影響 | 驗證時機 | 應對 |
|---|---|---|---|---|
| R1 | Citadel 與 Win32-OpenSSH 相容性未知 | 無法連 Windows 主機 | Phase 0 S1（🤖 `windows-host`） | **已解除**：Phase 0 實測可正常操作 |
| R2 | SwiftUI `Table` 拖出 file promise 支援不足 | 無法拖到 Finder | Phase 0 S3 | **已決議**：採 `NSTableView`（ADR-15） |
| R3 | SwiftUI `Table` 大量項目效能 | 大目錄卡頓 | Phase 0 S3（提前） | 同 R2 |
| R4 | QLPreviewPanel 與 SwiftUI 選取狀態同步困難 | Quick Look 手感差 | Phase 0 S2 | 由 AppKit 層持有選取狀態，SwiftUI 只做觀察 |
| R5 | Citadel 單一 SFTP 通道吞吐量不足 | 下載慢 | Phase 4 | Phase 0 已確認同一 handle 可並行 read（pipelining），實測達系統 `sftp` 的 151%（ADR-14）；500 MB 外部網路實測仍在 Phase 4 |
| R6 | Win32-OpenSSH 根目錄不列出磁碟 | 看不到 D 槽 | Phase 0 S1 | F5 手動輸入磁碟代號 |
| R7 | Windows 文字檔為 CP950，Quick Look 顯示亂碼 | 預覽體驗差 | 日常使用 | 延後項目「內建文字預覽」 |
| R8 | Citadel 維護狀態與供應鏈 | 長期相依風險 | 已檢查（2026-12-16） | 見下方說明 |
| R9 | Citadel 0.12.0 未必能在 Swift 6.3 / Xcode 27 編譯 | Phase 0 卡住 | Phase 0 S1 第一步 | **已解除**：Swift 6.4.4 編譯成功、0 警告 |
| R10 | Ad-hoc 簽章的 DMG 經 AirDrop／瀏覽器傳輸後被 Gatekeeper 擋下 | 使用機無法開啟 | Phase 2 | 「系統設定 → 隱私權與安全性 → 強制開啟」，或 `xattr -dr com.apple.quarantine`；以 `scp` 傳輸則不會有 quarantine |

**R8 檢查結果（2026-12-16）：** Citadel 最新版為 0.12.1（2026-04-04），之後約 8 個月無 commit，open issue 40 個。0.12.1 將 `swift-nio-ssh` 相依從作者本人的 fork（`Joannis/swift-nio-ssh`）改為第三方 fork（`Wellz26/swift-nio-ssh`），目的是支援 Mac Catalyst，與本專案無關。因此鎖定 `exact: "0.12.0"`，並將 `Package.resolved` 納入版控以固定傳遞相依的 commit。`SFTPTransport` 抽象層保留替換空間。

---

## 9. 附錄：架構決策紀錄（ADR）

**ADR-1｜只使用 SFTP，不實作 SCP 協定**
OpenSSH 自 9.0 起 `scp` 預設改走 SFTP，舊 SCP 協定為淘汰方向。SFTP 提供結構化的檔案屬性，不需解析 `ls` 輸出。

**ADR-2｜傳輸層採用 Citadel，鎖定 0.12.0**
使用者以 VPN 位址直連，不使用 ProxyJump；私鑰為 ed25519 且無 passphrase。在此條件下，系統 OpenSSH 的「繼承複雜設定」優勢不存在，而 Citadel 提供原生 async/await、型別化錯誤與完整的連線生命週期控制。
版本鎖定為 `exact: "0.12.0"`：0.12.1 將底層 `swift-nio-ssh` 換成第三方 fork，SSH 函式庫來源變更屬供應鏈風險，且該版本的改動（Mac Catalyst）與本專案無關。升級 Citadel 需先詢問使用者。

**ADR-3｜備案：OpenSSH 子程序**
若 Citadel 無法與 Win32-OpenSSH 正常運作，改為啟動 `ssh -s <alias> sftp`，透過 stdin/stdout 自行實作 SFTP v3 封包編解碼。由於 `SFTPTransport` 抽象層的存在，切換成本限於一個 adapter。

**ADR-4｜設定解析交給 `ssh -G`**
OpenSSH 的 config 規則（`Host *` 預設值、`Include`、`Match`）自行實作容易出錯。App 只掃描 alias 清單，解析交由系統 ssh。

**ADR-5｜Host key：讀取使用者 known_hosts，寫入 App 自有清單**
與 OpenSSH 行為一致的安全性，同時保證 App 不修改使用者的 ssh 設定檔。已知主機僅有其他類型的 key 時，比照 OpenSSH 視為未知並附加警告，而非視為不符。

**ADR-6｜預覽全部交給系統 Quick Look**
使用者已安裝 QLMarkdown，Markdown 渲染由系統處理。App 只負責快取與 `QLPreviewPanel` 整合。快取保留原始副檔名以確保 UTI 判斷正確。

**ADR-7｜快取放在 `$TMPDIR`，不使用 `/tmp`**
`/tmp` 為多使用者共享目錄；`$TMPDIR` 為每位使用者獨立。

**ADR-8｜不做編輯回存**
使用者在 Samba 上驗證過同步寫入造成的存檔卡頓。未來若實作，必須採非同步上傳＋衝突檢查。MVP 以唯讀快取副本明確表達「不會回存」。

**ADR-9｜不做本機面板與 File Provider**
Mac 上的本機面板就是 Finder，以拖放互通即可。File Provider 的工作量超過 MVP 兩倍，列為獨立的未來專案。

**ADR-10｜關閉 App Sandbox**
個人工具、不上架。需讀取 `~/.ssh/` 並執行系統 `ssh` / `ssh-keygen`。

**ADR-11｜以 XcodeGen 管理 Xcode 專案**
`project.pbxproj` 難以由 Agent 安全編輯，且易產生合併衝突。以 `project.yml` 為唯一來源，`.xcodeproj` 為產生物、不進版控。XcodeGen 為開發工具，不進入 App 的相依套件。

**ADR-12｜以 ad-hoc 簽章的 DMG 發佈到使用機**
開發機與使用機（MacBook Air）分離。不申請付費開發者帳號、不做公證；以 `scripts/make-dmg.sh` 使用系統內建 `hdiutil` 產生 DMG。代價是經 AirDrop／瀏覽器傳輸時，每個新版本首次開啟需手動放行（見 R10）。

**ADR-13｜最低系統版本 macOS 26**
App 只在使用者自己的 Mac（皆為 macOS 27）上執行，提高最低版本可減少 `#available` 分支並使用較新的 SwiftUI API。Citadel 本身要求 macOS 14，不受影響。

**ADR-14｜沿用 Citadel 的 SFTP 層，非 UTF-8 檔名標記為不可操作（Phase 0）**
Citadel 以 `String` 收送檔名，非 UTF-8 bytes 會被替換為 U+FFFD 而無法還原。Win32-OpenSSH 以 UTF-8 送出檔名、APFS 檔名必為 UTF-8，非 UTF-8 只可能出現在 Ubuntu 上的舊編碼檔名，因此不自寫 SFTP codec：adapter 遇到 U+FFFD 時回傳 `RemoteDirectoryEntry.nameUnavailable`，介面仍以 `RemoteName.raw` 為準。下載以同一 handle 的並行 read 解決吞吐量（Phase 0 實測 window 16 達系統 `sftp` 的 151%，逐筆 read 只有 27%）。升級為自寫 codec 的條件：實際需要操作非 UTF-8 路徑；Citadel 在 SFTP 層出現 adapter 無法補救的錯誤；調校後 500 MB 下載仍低於系統 `sftp` 的 70%。詳見 `docs/ADR/0001-phase0-spike.md`、`docs/ADR/0002-codex-discussions.md`。

**ADR-15｜檔案清單採 `NSTableView` 包裝（Phase 0 S3）**
兩種清單在 10,000 筆捲動、拖出到 Finder 都通過驗收，但只有 `NSTableView` 能完整實作 F6：`QLPreviewPanel` 的 data source／delegate 連動、面板開啟時以上下鍵移動選取、URL 延遲就緒時以 `refreshCurrentPreviewItem()` 更新；SwiftUI 的 `.quickLookPreview` 只接受已就緒的 URL，也無法與表格選取連動。拖出採 `NSFilePromiseProvider`，可取得放開位置並支援資料夾遞迴（F9）。SwiftUI 仍負責外殼（`NavigationSplitView`、工具列、對話框）。

**ADR-16｜側邊欄快速連結收在各主機底下（方案 A）**
比較過兩種佈局：(A) 每台主機可展開，常用資料夾列在該主機底下；(B) 比照 Finder 分成「喜好項目」與「主機」兩區，喜好項目為跨主機的資料夾清單。選擇 A：每台主機都有「下載」「文件」等同名資料夾，B 必須附上主機名稱才能區分，主機一多就成為一長串重複名稱；A 的歸屬一目了然，且常用資料夾可自動偵測、不需手動設定，同時保留既有的「釘選／主機」結構。代價是常用資料夾要先展開主機才看得到，以「記住展開狀態」緩解。

---

## 10. 修訂紀錄

### v1.5（2026-12-17，Phase 5 實作）

| 項目 | v1.5 |
|---|---|
| 上傳 | Finder 拖入，共用傳輸面板與佇列。同名時可取代、略過或保留兩者。 |
| 檔案操作 | 新增資料夾、行內改名、確認後遞迴刪除。 |
| 路徑與終端機 | 可複製純路徑或含主機別名的路徑，由 macOS「終端機」啟動互動式 SSH。 |

### v1.4（2026-12-17，Phase 4 實作）

| 項目 | v1.3 | v1.4 |
|---|---|---|
| 傳輸排程 | 並行上限 3、優先權三級 | 同左，另給 Quick Look 1 個保留名額；預覽與下載共用排程器 |
| 傳輸面板 | §3.1 草圖為視窗內區塊 | 工具列按鈕（整體進度環）＋popover，有新傳輸時自動打開 |
| 下載入口 | 拖到 Finder | 另有「檔案 › 下載」與右鍵「下載」，存到「下載項目」 |

### v1.3（2026-12-17，Phase 3 驗收後）

| 項目 | v1.2 | v1.3 |
|---|---|---|
| 側邊欄 | 只有主機（釘選／主機兩區） | 新增 F19：主機可展開，列出家目錄、桌面、文件、下載與使用者加入的資料夾（ADR-16） |
| 階段 | Phase 0–6 | 新增 Phase 3.5（F19），排在 Phase 4 之前 |
| 檔案清單 | 系統預設列高 | 列高 36 pt、圖示 32 pt（Phase 2 驗收回饋，見 ADR-0005） |
| App 圖示 | 無 | `design/AppIcon.svg` 為來源，`scripts/make-app-icon.swift` 產生 asset catalog |

### v1.2（2026-12-16，Phase 0 結論）

| 項目 | v1.1 | v1.2 |
|---|---|---|
| `SFTPTransport.realpath` | `String → String` | `RemotePath → RemotePath`；`RemotePath.currentDirectory` 代表 `"."`（使用者核准） |
| `SFTPTransport.listDirectory` | 回傳 `[RemoteItem]` | 回傳 `[RemoteDirectoryEntry]`（`.item`／`.nameUnavailable`）（使用者核准） |
| `RemoteName` 比較 | 未規定 | 身分、去重、路徑鍵一律以 `raw` 比較 |
| 平台偵測正規式 | `^/[A-Za-z]:/` | `^/[A-Za-z]:(/\|$)` |
| SFTP 層 | Citadel | 沿用 Citadel，非 UTF-8 檔名標記為不可操作，下載用並行 read（ADR-14） |
| 檔案清單元件 | 待 S3 決定 | `NSTableView` 包裝（ADR-15） |
| 風險 | R1、R2、R5、R9 未驗證 | R1、R9 解除，R2 決議，R5 已有解法（待 Phase 4 實測） |

### v1.1（2026-12-16）

| 項目 | v1.0 | v1.1 |
|---|---|---|
| 最低系統 | macOS 14 | macOS 26（ADR-13） |
| Citadel 版本 | 未指定 | 鎖定 `exact: "0.12.0"`，`Package.resolved` 進版控（ADR-2、R8） |
| Xcode 專案 | `RemoteFinder.xcodeproj` | XcodeGen `project.yml`，`.xcodeproj` 不進版控（ADR-11） |
| 發佈 | Sign to Run Locally | Ad-hoc 簽章＋DMG（ADR-12、R10）；開發機與使用機（MacBook Air）分離 |
| Bundle ID | 未指定 | `com.eggmaster.RemoteFinder` |
| 測試框架 | XCTest / Swift Testing | 只用 Swift Testing；整合測試以 trait 控制開關 |
| 容器環境 | Docker | OrbStack；sshd 金鑰由 `docker/setup.sh` 產生、私鑰不進版控、映像鎖版本 |
| S1 金鑰 | 寫死 `~/.ssh/id_ed25519` | `spike-cli <alias>`，經 `ssh -G` 解析 |
| 目標主機 | 只有描述 | 明確 alias：`linux-host`、`windows-host`（Windows） |
| 真實主機驗證 | 🧑 使用者執行 | 🤖 Agent 直接執行，受 §7「遠端主機操作規範」約束 |
| Host key 判定 | 已知 / 未知 / 不符 | 新增「僅有其他類型」→ 未知附警告（ADR-5） |
| S2 / S3 | 各自獨立 | 合併為 `Spikes/RemoteFinderSpike`，並排比較 SwiftUI `Table` 與 `NSTableView`，提前驗證 R3 |
| 版控 | 未指定 | 本機 git、無 remote；`CLAUDE.md` / `AGENTS.md` 不進版控 |
