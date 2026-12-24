# ADR-0008｜Phase 5 實作紀錄：檔案操作

- 日期：2026-12-17
- 狀態：Phase 5 完成。使用者於 2026-12-17 在 MacBook Air 上以 0.5.0 驗收兩台主機的 F13–F18，均通過。
- 相關：開發計畫 §4 F13–F18、§5 Phase 5、ADR-5、ADR-14、ADR-15

---

## 1. 模組與檔案

| 位置 | 內容 |
|---|---|
| `RemoteKitTransfer/TransferEngine.swift`、`UploadJob.swift`、`UploadPlan.swift` | 上傳共用下載排程器、傳輸面板與重試流程。資料夾遞迴掃描、暫存及發布。 |
| `RemoteKitSession/RemoteFileOperations.swift`、`BrowserModel.swift` | 驗證名稱、建立資料夾、改名、遞迴刪除與刷新瀏覽清單。 |
| `RemoteKitCore/RemotePath.swift`、`RemoteKitSSH/TerminalSessionCommand.swift` | 剪貼簿路徑格式及互動式 SSH 啟動指令。 |
| `App/AppKitBridges/`、`App/Commands.swift` | Finder 拖入、衝突與刪除確認、行內改名、剪貼簿與 Terminal 橋接、選單及快捷鍵。 |

## 2. 設計決定

- **上傳**和下載使用同一個排程器。資料夾算一項傳輸，最多同時上傳四個檔案。接收 Finder 拖來的一般檔案與資料夾，保留空子資料夾。掃描遇到本機符號連結或其他特殊檔案時，傳輸在寫入遠端之前失敗。
- **同名處理**以父目錄列表確認目標，能辨識失效的符號連結。略過會保留舊項目。保留兩者沿用下載的命名方式，例如 `a 2.tar.gz`。取代資料夾會整棵替換，確認視窗會提醒舊資料夾的內容將永久移除。
- **刪除**在使用者確認後，先檢查整個批次，再由子項目向上移除。無法列出的資料夾或無法編碼的名稱會中止預檢。符號連結只移除連結本身。移除途中發生權限變更或斷線時，清單會更新並呈現錯誤，已完成的刪除仍會生效。
- **Windows 大小寫改名**先把原項目移到同一磁碟上的暫存資料夾，再移到新名稱。若第二次改名失敗，會嘗試恢復原名。Windows 檔名輸入會先檢查保留名稱、分隔字元與尾端句點或空格。
- **複製路徑**有兩個格式。帶主機名稱的路徑一律採 SFTP 格式，例如 `windows-host:/C:/Users/admin`。純路徑採用主機的原生格式，例如 `C:\Users\admin`。
- **終端機**透過 Launch Services 開啟只限目前使用者存取的暫存 `.command`，啟動後由腳本自行清理。OpenSSH 強制核對已知主機金鑰，關閉自動更新、IP 記錄與連線共用。使用者的 known_hosts 和 App 信任清單都以唯讀方式使用。

## 3. 與計畫書不同之處

- 除了拖到清單空白處以上傳到目前路徑，也可以把項目直接拖到目標資料夾列。
- Citadel 0.12.0 提供標準 SFTP 改名。上傳先完成遠端暫存，再用改名發布。取代需要先把舊項目移往暫存，再發布新版，兩次改名之間可能短暫看不到正式名稱。遇到發布失敗會嘗試還原。若斷線使 App 無法確認結果或無法清理，傳輸面板會顯示需要檢查的暫存位置。
- macOS「終端機」以 `.command` 開啟工作階段。POSIX 主機會切到指定目錄再啟動登入 shell。Windows 主機會先在 Terminal 顯示原生路徑，再開始互動式 SSH。

## 4. 實作上遇到的坑

- SFTP 的 `stat` 會跟隨符號連結。上傳衝突與刪除預檢一律使用父目錄列表辨識連結，避免把斷裂連結當成空位或走入資料夾連結。
- 名稱含單引號、空白或 shell 字元時，Terminal 啟動器與遠端 `cd` 各有一層引號。單元測試用本機 shell 逐層驗證，涵蓋清理啟動檔及進入帶單引號的資料夾。
- 清單以欄位編輯器行內改名。Enter 開始或提交，Esc 取消。清單因瀏覽路徑或內容版本變動而重新載入時，會取消當前編輯。

## 5. 驗證結果

- `swift test` 通過 168 項單元測試。
- `RUN_INTEGRATION=1 swift test` 通過 27 項 Docker SFTP 整合測試。另單獨執行兩項 Docker 停滯測試，連線恢復和下載重試均通過。
- App Debug 建置成功。Xcode 的 AppIntents metadata 步驟與 SwiftPM 的 BigInt manifest 各有一則工具或相依套件警告。
- `0.5.0` Release 已封裝為 ad-hoc 簽章 DMG。映像檔核對碼、掛載後的 App 版本與簽章，以及 `/Applications` 捷徑均已驗證。

## 6. 🧑 實機驗收清單

使用者已在 MacBook Air 安裝 0.5.0，並回報 `linux-host` 與 `windows-host` 上的 F13–F18 均通過。

- [x] 從 Finder 拖入包含檔案及空子資料夾的資料夾。確認上傳出現在傳輸面板。
- [x] 對相同名稱依序測試「略過」、「保留兩者」與「取代」，確認各次的遠端結果。
- [x] 按 ⇧⌘N 建立資料夾，選取後按 Enter 行內改名。在 `windows-host` 另測僅改變大小寫。
- [x] 選取測試資料夾按 ⌘⌫。先取消並確認內容仍在，再確認刪除，檢查子目錄與檔案一起移除。
- [x] 從右鍵選單複製兩種路徑並貼到文字編輯器確認格式。在 POSIX 主機開啟含空白與引號的目錄，使用「在此開啟終端機」並確認工作目錄。在 Windows 主機確認 Terminal 顯示原生路徑，且能進入互動式 SSH。


## 7. 0.5.1 終端機偏好

「在此開啟終端機」會先查找 Ghostty，找不到時使用 macOS「終端機」。兩者都透過 Launch Services 開啟原有的暫存 `.command`。Ghostty 可能先顯示執行確認。

- [x] 2026-12-17 使用者在 MacBook Air 上以 0.5.1 確認 `linux-host` 與 `windows-host` 都能從右鍵選單正常開啟 Ghostty。
