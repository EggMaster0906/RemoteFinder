# ADR-0001｜Phase 0 技術驗證（Spike）結論

- 日期：2026-12-16
- 狀態：**Phase 0 完成**（S0–S3 全部通過；S2／S3 由 🧑 使用者於 2026-12-16 驗收 8 項全數通過）
- 相關文件：[0002-codex-discussions.md](0002-codex-discussions.md)（與 Codex 的技術討論紀錄）
- 相關：開發計畫 §5 Phase 0、§8 風險 R1／R2／R3／R4／R6／R9、§9 ADR-2／ADR-3／ADR-5

---

## 1. 環境實況

| 項目 | 計畫記載 | 實際 | 影響 |
|---|---|---|---|
| Swift | 6.3 | **6.4.4**（swiftlang-6.4.4.3.6） | 無；Citadel 0.12.0 照常編譯 |
| Xcode | 27.3 | 27.3（27C47） | — |
| Docker | OrbStack | OrbStack，Docker Engine 29.8.2 | 見 §2 的 bind mount 問題 |

---

## 2. S0｜專案骨架

- `Packages/RemoteKit/Package.swift`：`swift-tools-version: 6.2`、`.macOS(.v26)`、Citadel `exact: "0.12.0"`。`Package.resolved` 已進版控。
  - 解析結果：`swift-nio-ssh` 來自 `Joannis/swift-nio-ssh` 0.3.5（作者本人的 fork，符合 ADR-2 的用意）。
  - **偏離：** Citadel 沒有 `@_exported import` NIO／NIOSSH／Crypto，但 `spike-cli` 需要直接使用 `NIOSSHPublicKey`、`ByteBuffer`、`Curve25519` 等型別，所以在 `Package.swift` 明確宣告了 `swift-nio-ssh`（`"0.3.4" ..< "0.4.0"`，與 Citadel 相同）、`swift-nio`、`swift-crypto`。三者原本就是傳遞相依，宣告後 `Package.resolved` **沒有任何變動**，沒有引入新套件。
- `docker/`：`Dockerfile`（`alpine:3.22.2` + `openssh-server`）、`sshd_config`、`compose.yaml`（只綁 `127.0.0.1:2222`）、`setup.sh`、`.dockerignore`。
  - `setup.sh` 在 `docker/keys/` 產生測試 client key、固定 host key、測試 `known_hosts`，以及供 `ssh -F` 使用的測試 `ssh_config`（alias `remotefinder-docker`）。私鑰不進版控。
  - **坑：** OrbStack 對 `~/Documents` 底下路徑做 bind mount 時，容器內讀取會卡住（`docker exec`／`docker rm -f` 都無回應，只能 `orbctl stop/start` 解除）。推測是 macOS 隱私權（TCC）限制 OrbStack 存取「文件」資料夾。**解法：** 改在 build 時以 `COPY keys/server/` 把測試金鑰複製進映像，不使用 bind mount。金鑰重新產生後需 `docker compose up -d --build`。
- `project.yml`：`RemoteFinderSpike` target（macOS 26、ad-hoc 簽章 `CODE_SIGN_IDENTITY: "-"`、Sandbox 關閉）。`xcodegen generate` 與 `xcodebuild` 皆成功。

---

## 3. S1｜Citadel 相容性

### 3.1 結論

**Citadel 0.12.0 可用，不需啟動 ADR-3 備案。** 風險 R1（Win32-OpenSSH 相容性）與 R9（Swift 6.x 編譯）解除。

| 目標 | 連線 | host key | realpath | list | stat | 下載 | 上傳 | mkdir |
|---|---|---|---|---|---|---|---|---|
| Docker sshd（Alpine OpenSSH） | ✅ | ✅ 已知 | ✅ `/home/tester` | ✅ | ✅ | ✅ 1 MiB 與系統 `sftp` 逐位元組一致 | ✅ | ✅ |
| `linux-host`（Ubuntu 24.04.5） | ✅ 0.12s | ✅ 已知 | ✅ `/home/alice` | ✅ | ✅ | ✅ | ✅（僅 `/tmp/remotefinder-spike/`） | ✅（僅建立上述資料夾） |
| `windows-host`（Win32-OpenSSH） | ✅ | ✅ 已知 | ✅ `/C:/Users/admin` | ✅ | ✅ | ✅ | ✅（僅 `.../Temp/remotefinder-spike/`） | ✅（僅建立上述資料夾） |

UTF-8 中文檔名（`中文檔名 測試.txt`）在兩台真實主機上皆可上傳、列出、下載並逐位元組一致。

### 3.2 採用的 API

```swift
// 私鑰：OpenSSH 格式 ed25519（無 passphrase）
let key = try Curve25519.Signing.PrivateKey(sshEd25519: Data(contentsOf: keyURL))
// 有 passphrase 時為 decryptionKey: 參數，本專案不支援

// 連線：host key 驗證一律走 .custom(...)，嚴禁 .acceptAnything()
let client = try await SSHClient.connect(
    host: hostname, port: port,
    authenticationMethod: .ed25519(username: user, privateKey: key),
    hostKeyValidator: .custom(validator),   // NIOSSHClientServerAuthenticationDelegate
    reconnect: .never,
    connectTimeout: .seconds(15))

// SFTP
let sftp = try await client.openSFTP()
try await sftp.getRealPath(atPath: ".")
try await sftp.listDirectory(atPath: path)          // [SFTPMessage.Name]，取 .components
try await sftp.getAttributes(at: path)              // stat（會跟隨 symlink）
let file = try await sftp.openFile(filePath: path, flags: .read)
try await file.read(from: offset, length: 32 * 1024) // 回空 ByteBuffer 代表 EOF
try await file.write(buffer, at: offset)
try await sftp.createDirectory(atPath: path)
```

- `validateHostKey(hostKey:validationCompletePromise:)` 在 NIO event loop 上同步呼叫。做法：**連線前**先用 `ssh-keygen -F` 查好 known_hosts，validator 只做記憶體內比對，不在 event loop 上執行子程序。
- 由 `NIOSSHPublicKey` 取 OpenSSH 字串：`String(openSSHPublicKey: hostKey)` → `"ssh-ed25519 AAAA..."`；SHA256 指紋自行計算，已確認與 `ssh-keygen -lf` 輸出一致。

### 3.3 Host key 判定（§3.4 規則）

`spike-cli` 已實作四種判定，以 Docker sshd 搭配不同測試 known_hosts 驗證：

| known_hosts 內容 | 判定 | 結果 |
|---|---|---|
| 同類型、相同 key | 已知 | 連線成功 |
| 同類型、不同 key | 不符 | 拒絕 ✅ |
| 只有 `ecdsa-sha2-nistp256` | 未知，附「已有其他類型」警告 | 拒絕（spike 不做 TOFU）✅ |
| 空 | 未知 | 拒絕（spike 不做 TOFU）✅ |

**host key 類型協商（`windows-host`）：** 伺服器有 ed25519／rsa／ecdsa 三種 key，Citadel 協商出 **`ssh-ed25519`**。swift-nio-ssh 的 client 端 host key 演算法是**寫死的靜態順序**：`ssh-ed25519`、`ecdsa-sha2-nistp384`、`ecdsa-sha2-nistp256`、`ecdsa-sha2-nistp521`（加上全域註冊的自訂演算法），**無法像 OpenSSH 那樣依 known_hosts 已有的類型調整偏好**（`SSHKeyExchangeStateMachine.swift:481-528`）。影響見 §4。

### 3.4 Windows（Win32-OpenSSH）行為

- `realpath(".")` = `/C:/Users/admin`。`realpath("/C:")` = `/C:/`（補上斜線）；`realpath("C:/Users")` = `/C:/Users`。
- **平台偵測規則需修正：** 計畫寫 `^/[A-Za-z]:/`，但為涵蓋 `/C:` 這類結果，應改為 `^/[A-Za-z]:(/|$)`。
- `realpath("/")` = `/`；**列出 `/` 會回傳所有存在的磁碟**（此機只有 `C:`，條目 filename 為 `"C:"`，不含 `.`／`..`）。風險 R6 部分解除：根目錄會列出磁碟，F5 的磁碟選單可以先列 `/` 的結果，再保留手動輸入。
- `/D:/`、`/E:/` 不存在時，`stat`／`list` 回 `SSH_FX_NO_SUCH_FILE`。此機沒有 D 槽，**無法驗證**存在的第二顆磁碟能否存取。
- longname 權限欄為 `drwx******`、owner／group 為 `-`；`permissions` 屬性為合成值（目錄 `40700`），**不具意義**，F3 在 Windows 隱藏權限欄的決定正確。

### 3.5 其他觀察

- Citadel `listDirectory` 會先反覆 `realpath` 直到結果不變，再 `opendir`。
- Ubuntu 的 `sftp-server` 對 symlink 的 longname 不附 `-> target`；`listDirectory` 的屬性來自 lstat（類型為 symlink），`getAttributes`（stat）會跟隨連結。Phase 6 處理 symlink 時要另外 stat。
- `spike-cli getp <remote> <local> [window]`：同一 handle 並行 read 的下載實作（見 §4）。
- 錯誤以 `SFTPMessage.Status` 形式拋出（例如 `code: SSH_FX_NO_SUCH_FILE`），Phase 1 需對應到具體的錯誤 enum。
- Citadel 會透過 swift-log 在 stdout 印 `SFTP connection opened` 等 info 訊息。正式程式需設定 `logger:` 參數或 LoggingSystem，避免干擾。

---

## 4. 待決議題：Citadel 的檔名編碼與傳輸效能

閱讀 Citadel 原始碼後發現三個影響 Phase 1 的問題，與 Codex 討論兩輪並實測（完整紀錄見 [0002-codex-discussions.md](0002-codex-discussions.md)）：

| 問題 | 結論 |
|---|---|
| Citadel 以 `String` 收送檔名，非 UTF-8 bytes 被替換為 U+FFFD，無法還原（`ByteBuffer.getString`） | **維持 ADR-2，不自寫 SFTP codec。** Win32-OpenSSH 以 UTF-8 送出檔名、APFS 檔名必為 UTF-8，非 UTF-8 只可能出現在 Ubuntu 上的舊編碼檔名。Adapter 遇到 U+FFFD 時回傳「名稱無法無損解碼」的項目並停用操作；介面仍以 `RemoteName.raw` 為準，日後可換成自寫 codec 而不改介面 |
| `listDirectory` 內部會反覆 realpath 且不關閉目錄 handle | Adapter 先自行 realpath 並檢查 U+FFFD；目錄 handle 洩漏在 Phase 1 處理（評估短生命週期子通道） |
| `SFTPFile.read` 逐筆等待，VPN 下只有系統 `sftp` 的 27% | **同一 handle 並行 read 可行**：window 16 時達 53.9 MB/s（系統 `sftp` 的 151%），結果逐位元組一致。R5 以此解決 |
| NIOSSH 的 host key 演算法順序寫死（ed25519 優先） | 接受。已知主機若只記錄 ecdsa、伺服器也有 ed25519，會走「未知＋其他類型警告」，需使用者確認一次後寫入 App 清單。這與 ADR-5 一致，不需變更 |

**需要使用者確認（§7「修改公開型別語意」）：** Phase 1 的 `SFTPTransport` 草案擬改為 `realpath(_: RemotePath) -> RemotePath`、`listDirectory` 回傳 `[RemoteDirectoryEntry]`（`.item(RemoteItem)`／`.nameUnavailable(displayName:)`），`RemotePath` 增加 `.currentDirectory`（代表 `.`）。

**計畫書建議修正：** §3.4 平台偵測的正規式 `^/[A-Za-z]:/` 改為 `^/[A-Za-z]:(/|$)`。

---

## 5. S2／S3｜Spike App

`Spikes/RemoteFinderSpike`（`xcodegen generate` 後以 Xcode 或 `xcodebuild` 建置）。視窗左右並排兩種清單，下方是事件記錄（毫秒時間戳），所有事件也會以 `os.Logger`（subsystem `com.eggmaster.RemoteFinder`、category `spike`）輸出。

| 區塊 | NSTableView 包裝（左） | SwiftUI `Table`（右） |
|---|---|---|
| 空白鍵 | `QLPreviewPanel`（`acceptsPreviewPanelControl` ＋ data source／delegate） | `.quickLookPreview($url)` |
| 面板開啟時上下鍵 | `previewPanel(_:handle:)` 把 ↑↓ 轉給表格 → 選取改變 → `reloadData()` | 不支援（modifier 只吃已就緒的 URL） |
| URL 延遲就緒 | 未就緒時回傳 `previewItemURL = nil`（或 placeholder 檔），下載完成且仍是目前項目時 `refreshCurrentPreviewItem()` | 下載完成後才設定 binding |
| 拖出 | `NSFilePromiseProvider`；Finder 呼叫 `writePromiseTo:` 時才開始模擬下載；資料夾以 `UTType.folder` 遞迴寫入 | `TableRow.draggable(Transferable)`，`FileRepresentation` 的 exporting closure 何時被呼叫會寫進事件記錄 |
| 10,000 筆 | 工具列「10,000 筆」按鈕，事件記錄會顯示 `reloadData` 耗時 | 同一份資料 |

模擬下載：延遲可調（0–3 秒，預設 1.5 秒），檔案寫入 `$TMPDIR/RemoteFinderSpike/cache/<id>/<原始檔名>`，保留副檔名。樣本有 `.md`、`.txt`、`.png`、`.pdf`、`.json`、中文檔名 `.md`，每 10 筆有一個資料夾（含子資料夾）。

**實作上遇到的坑：**

- QuickLookUI 的 `acceptsPreviewPanelControl`／`begin`／`endPreviewPanelControl` 與 `QLPreviewPanelDataSource`／`Delegate` 在 macOS 27 SDK 中**沒有標註 `@MainActor`**，Swift 6 下要以 `nonisolated` 實作，再用 `MainActor.assumeIsolated` 橋接（實際一律在主執行緒呼叫）。
- `NSFilePromiseProviderDelegate.operationQueue(for:)` 是 AppKit 的 API 要求，回傳 `OperationQueue`（不是 `DispatchQueue`）；`writePromiseTo:` 內只啟動 `Task { @MainActor in ... }`，完成後再呼叫 completion handler，不阻塞 queue。
  - **2026-12-24 補充：** SDK 將 `operationQueue(for:)` 標為 `@MainActor`，但接收端使用 `NSFilePromiseReceiver` 時，系統會從背景 queue 呼叫。不可在其中使用 `MainActor.assumeIsolated`（spike 仍是這種寫法，不要照抄）。
- `@Observable` 類別不能用 `lazy var`。

### 5.1 🧑 使用者驗收清單

先準備 QLMarkdown：**QLMarkdown.app 已安裝，但它的 Quick Look 擴充目前沒有註冊**（`pluginkit -m` 查無）。請先開啟一次 `/Applications/QLMarkdown.app`，再到「系統設定 → 一般 → 登入項目與延伸功能 → Quick Look」確認「Markdown QL Extension」已勾選。

開啟 App：

```bash
open build/DerivedData/Build/Products/Debug/RemoteFinderSpike.app
```

| # | 動作 | 預期 | 對應項目 |
|---|---|---|---|
| 1 | 左側點 `00000-README.md`，按空白鍵 | 面板出現，約 1.5 秒後顯示內容 | S2-1、S2-3 |
| 2 | 面板開著，按 ↓ 數次 | 選取移動、預覽跟著換；未下載的項目先顯示「載入中」再出現內容 | S2-2、S2-3 |
| 3 | 勾選「未就緒時顯示 placeholder」重複 2 | 比較 nil URL 與 placeholder 哪一種體驗較好 | S2-3 |
| 4 | 預覽 `.md` 檔 | 看到渲染後的標題與表格（QLMarkdown），而不是純文字 | S2-4 |
| 5 | 從左側拖一個檔案、一個 `folder-xxxxx` 到 Finder 桌面 | 放開後事件記錄才出現「Finder 要求寫入」，約 1.5 秒後檔案出現；資料夾含 `a.md`、`b.txt`、`sub/c.txt` | S3-2 |
| 6 | 從右側（SwiftUI）拖一個檔案到 Finder | 記錄「SwiftUI export closure 被呼叫」的時間點：拖曳開始時還是放開後？檔名是否正確？ | S3-2 |
| 7 | 按「10,000 筆」，左右兩側各快速捲動、拖曳捲軸 | 回報是否卡頓 | S3-3 |
| 8 | 右側按空白鍵 | 確認 SwiftUI 版 Quick Look 的表現（參考） | S2 比較 |

### 5.2 驗收結果與 S3 結論

使用者回報 8 項**全數通過**（含 QLMarkdown 渲染、面板開啟時上下鍵連動、URL 延遲就緒、兩種清單的拖出到 Finder、10,000 筆捲動）。App 的事件記錄使用 `os.Logger` info 等級，系統不會長期保存，因此本文件沒有附上時間戳證據；第 6 項（SwiftUI exporting closure 的呼叫時機）的細節也沒有另外記錄。

**結論：正式 App 的檔案清單採 `NSTableView` 包裝**（計畫書 ADR-15）。兩者在效能與拖出上都過關，決定因素是 Quick Look：

- `QLPreviewPanel` 需要 responder chain 上的元件提供 data source／delegate，才能做到「面板開啟時上下鍵移動選取」與「URL 延遲就緒後 `refreshCurrentPreviewItem()`」。SwiftUI 的 `.quickLookPreview` 只接受已就緒的 URL，也無法與表格選取連動，無法滿足 F6／F7。
- `NSFilePromiseProvider` 能取得 Finder 放開的位置，直接下載到目的地並支援資料夾遞迴（F9）。SwiftUI `Transferable` 只能交出一個暫存檔，由 Finder 再複製。
- SwiftUI 仍負責外殼（`NavigationSplitView`、工具列、對話框）。

---

## 6. 遠端暫存資料夾

Spike 在真實主機建立的暫存資料如下。**2026-12-16 經使用者同意後已全部清除**：以 `spike-cli <alias> cleanup` 透過 SFTP 刪除（白名單寫死、只刪一般檔案、先 `--dry-run` 確認），之後 `stat` 兩個資料夾皆回 `SSH_FX_NO_SUCH_FILE`。

| 主機 | 路徑 | 內容 |
|---|---|---|
| `linux-host` | `/tmp/remotefinder-spike/` | `up-ubuntu.txt`、`中文檔名 測試.txt`、`rand20m.bin`（20 MiB，效能測試用） |
| `windows-host` | `/C:/Users/admin/AppData/Local/Temp/remotefinder-spike/` | `up-win.txt`、`中文檔名 測試.txt` |
