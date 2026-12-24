# ADR-0003｜Phase 1 實作紀錄：RemoteKit 核心

- 日期：2026-12-16
- 狀態：Phase 1 完成
- 相關：開發計畫 §3.3、§3.4、§5 Phase 1、ADR-14

---

## 1. 模組與檔案

| 模組 | 內容 |
|---|---|
| `RemoteKitCore` | `HostPlatform`、`RemoteName`、`RemotePath`、`RemoteItem`、`RemoteDirectoryEntry`、`HostProfile`、`RemoteKitLog`（不依賴第三方套件） |
| `RemoteKitSSH` | `ProcessRunner`、`HostCatalog`、`HostKeyVerifier`、`SFTPTransport`、`CitadelTransport` |
| `RemoteKitSession` | `SessionState`、`HostSession`、`SessionManager`、`PlatformStore` |

測試：`RemoteKitCoreTests`（23）、`RemoteKitSSHTests`（27）、`RemoteKitSessionTests`（18）、`IntegrationTests`（19 個需 `RUN_INTEGRATION=1`；另有 1 個 `docker pause` 停滯測試需再加 `RUN_DOCKER_PAUSE=1` 單獨執行）。

`Package.swift` 另外宣告了 `swift-log`（Citadel 的傳遞相依，版本範圍相同），用來把 Citadel 的 swift-log 輸出導向 no-op handler；`Package.resolved` 無變動。

---

## 2. 與計畫書草案不同的細節（語意不變）

- `RemotePath.sftpString` 改為 `String?`，新增 `sftpBytes: Data`。含非 UTF-8 成分的路徑 `sftpString` 為 nil，`CitadelTransport` 以 `TransportError.pathNotEncodable` 拒絕送出（ADR-14「送出前嚴格驗證 UTF-8」）。
- `RemoteItem.name` 由 `path.lastComponent` 推得，不另外儲存，避免兩者不一致。
- `HostProfile` 新增 `knownHostsFiles`：取自 `ssh -G` 的 `userknownhostsfile`。整合測試即透過這個欄位使用 `docker/keys/known_hosts`，走真實的 `HostKeyVerifier` 路徑。
- `HostKeyVerifier.trust(_:)` 接收 `HostKeyChallenge`（由 transport 在未知 key 時丟出），不直接接收 `HostKey`。
- Windows 的 `displayString` 採 `C:\Users\admin` 形式；根目錄 `/` 顯示為 `/`。
- `RemoteName` 拒絕空字串、`.`、`..`，以及含 `/` 或 NUL 的名稱。

---

## 3. 實作中發現的問題與對策

| # | 問題 | 對策 |
|---|---|---|
| 1 | **Citadel 的自訂認證 delegate 只會被詢問一次**：`SSHAuthenticationMethod` 內部的 implementations 用完就判定失敗，無法在同一條連線依序嘗試多把私鑰 | 每把私鑰各建立一次連線；`allAuthenticationOptionsFailed` 時換下一把，全部失敗才回報 `authenticationFailed` |
| 2 | **`FileHandle.bytes` 同時讀兩個 pipe 會互相卡住**：stderr 上的阻塞讀取擋住 stdout，子程序寫滿 64 KiB 緩衝區後無法結束 | `SystemProcessRunner` 改用各 pipe 自己的 `readabilityHandler`，以 `terminationHandler` 等待結束，並加上逾時 watchdog |
| 3 | **測試執行器忽略 SIGPIPE，子程序會繼承**：`yes \| head` 這類依賴 SIGPIPE 結束的指令會卡住 | 測試改用不依賴 SIGPIPE 的指令；正式程式只執行 `ssh -G`、`ssh-keygen -F`，不受影響 |
| 4 | **OpenSSH 9.8+ 的 `PerSourcePenalties`**：host key 被拒的連線屬於「未嘗試認證」，累積後整個來源 IP 會被封鎖（測試中觀察到 16 秒） | 測試用 sshd 設定 `PerSourcePenalties no` 與 `MaxStartups 200`。正式使用時，確認指紋後立即重連只累積 1 秒懲罰，低於預設 15 秒的啟用門檻，不會觸發；但若使用者短時間內反覆拒絕指紋，較新的伺服器可能暫時拒絕連線 |
| 5 | **Citadel 的 `listDirectory` 不關閉目錄 handle**（codex 第 1 輪指出） | 每次列目錄使用短生命週期的 SFTP 子通道（`withSFTP`），關閉通道即回收 handle。Docker 上連續 300 次列目錄共 0.51 秒（每次約 1.7 ms） |
| 6 | **Citadel 的請求沒有截止時間，也無法取消** | `CitadelTransport.perform` 為一般操作加上截止時間（預設 30 秒）；逾時就關閉 SSH 連線，Citadel 會讓等待中的請求以 `connectionClosed` 失敗（`SFTPClient.swift:55-60`）。`openSFTP` 也納入此機制 |
| 7 | 握手卡住會不會讓重連永久停住？ | Citadel 內建 10 秒 `loginTimeout`（`ClientSession.swift:172`）涵蓋握手與認證。以 `docker pause` 停滯 15 秒實測：停滯 2.5 秒後偵測到並進入重連；第 1 次重連在約 10 秒後失敗、第 2 次接著嘗試；恢復後約 0.2 秒重新連上 |
| 8 | Citadel 的 swift-log 會印到 stdout | 傳入 `SwiftLogNoOpLogHandler` 的 logger，改由 `os.Logger` 記錄 |

---

## 4. 驗證結果

- `swift test`：68 個單元測試通過，0 個警告（Citadel 相依套件 BigInt 的 manifest 警告除外）。HostSession 的時間相依測試連跑 15 次全數通過。
- `RUN_INTEGRATION=1 swift test`：19 個整合測試通過，連跑 3 次皆穩定。涵蓋 list、stat、read、download、upload、mkdir、rename、remove、權限不足、不存在、非 UTF-8 檔名（`.nameUnavailable`）、非 UTF-8 路徑拒絕送出、取消下載刪除不完整檔案、host key 未知→確認→連線、不符、無可用私鑰、錯誤私鑰、第二把私鑰成功、Session 斷線自動重連。
- `RUN_DOCKER_PAUSE=1`：網路停滯→逾時→重連→恢復，通過。
- 🤖 真實主機唯讀檢查（臨時測試，未進版控；信任清單放暫存位置）：
  - `linux-host`：家目錄 `/home/alice`、posix、61 項、無無法解碼的檔名
  - `windows-host`：家目錄 `/C:/Users/admin`（顯示 `C:\Users\admin`）、windows、55 項；根目錄只有 `C:`；`/C:/` 有 16 項，其 parent 為 `/`
