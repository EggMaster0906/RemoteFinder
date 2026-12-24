# ADR-0005｜Phase 3 實作紀錄：預覽與開啟

- 日期：2026-12-17
- 狀態：Phase 3 完成，使用者已於 2026-12-17 驗收通過
- 相關：開發計畫 §3.4 PreviewCache、§4 F6–F8、§5 Phase 3、ADR-6、ADR-7、ADR-8、ADR-15

---

## 1. 模組與檔案

| 位置 | 內容 |
|---|---|
| `RemoteKitTransfer/PreviewCache.swift` | `actor`：`<root>/<sha256>/<原始檔名>`、metadata、`0444`、LRU、清除 |
| `RemoteKitTransfer/PreviewLoader.swift` | `actor`：`stat` 比對版本 → 快取或下載；同一檔案的請求共用一次下載；離線時退回既有副本 |
| `RemoteKitTransfer/PreviewController.swift` | `@MainActor`：選取預取（≤ 10 MB、選取移開即取消）、預覽／開啟的入口、清除快取 |
| `App/AppKitBridges/QuickLookCoordinator.swift` | `QLPreviewPanel` 的 data source／delegate：載入中狀態、上下鍵連動、完成後 `refreshCurrentPreviewItem()` |
| `App/AppKitBridges/FileListTableView.swift` | 空白鍵、responder chain 接上面板、選取變更通知預取、雙擊開啟（`FileOpener`） |

新增 `RemoteKitTransfer` target（§3.2 已規劃），依賴 Core、SSH、Session；Phase 4 的 `TransferEngine` 也會放在這裡。

---

## 2. 關鍵行為

**每次預覽都先 `stat`。** 清單中的 mtime／size 可能是舊的（使用者沒有重新整理），只靠它比對會讓「遠端修改後再次預覽取得新版」失效。因此 `PreviewLoader` 每次都先 `stat`：版本相同就直接用快取，不同才下載。代價是一次往返（實測見 §4），換來的是不會預覽到舊版。`stat` 因斷線類錯誤（未連線、中斷、逾時、連線失敗）失敗時，退回既有的副本；權限不足等其他錯誤照常顯示。

**Quick Look 先顯示、再驗證。** `PreviewController` 記住每個檔案最近一次的副本。面板要求項目時，若有副本就先顯示，同時在背景驗證；只有快取換成新版（新的 inode）時才 `refreshCurrentPreviewItem()`，避免畫面閃爍。沒有副本時標題顯示「（載入中…）」，完成後刷新；失敗時標題附上錯誤訊息。面板關閉後清空項目，下次開啟重新驗證。

**去重與取消。** 同一檔案同時被預取與 Quick Look 要求時只下載一次。每個請求是一位「等待者」，取消只會讓自己離開；最後一位離開時才取消下載，並由 transport 刪除不完整的檔案。選取移開時，預取與面板的請求都會取消。

**快取寫入。** 先下載到 `<root>/.partial/<uuid>/<檔名>`，完成後才移入 `<root>/<digest>/`，設為 `0444` 並寫入 `<root>/<digest>.json`。下載失敗或取消時原本的副本保持不變。啟動後第一次使用時讀入 metadata，並清掉殘留的暫存檔與沒有 metadata 的資料夾。

---

## 3. 與計畫書不同之處

- **優先權尚未實作。** §3.4 的「使用者操作 > Quick Look > 預取」屬 `TransferEngine`（Phase 4）。目前預取與 Quick Look 共用同一次下載，彼此不會重複；雙擊開啟大檔案時沒有進度顯示，留待 Phase 4 的傳輸面板。
- **metadata 放在 `<root>/<digest>.json`**，不放在項目資料夾內，避免與遠端檔名（例如 `meta.json`）衝突。
- **伺服器未提供 mtime 或 size 時一律重新下載**（無法判斷版本）。
- **資料夾不能預覽。** 只選資料夾時按空白鍵會發出提示音；symlink 以 `stat` 判斷，指向檔案時可預覽與開啟，指向資料夾時雙擊會進入。
- **`BrowserModel` 新增 `onOpenFile`**（App 設為「下載並以預設 App 開啟」），`session` 與 `showError(_:)` 改為 `public`，讓 `RemoteKitTransfer` 與 App 使用。語意不變。
- **「清除預覽快取」放在 App 選單**（設定項目之後），不需確認：快取只是暫存副本。
- **Phase 2 驗收回饋：** 清單列高 36 pt、圖示 32 pt，比照使用者調大後的 Finder 列表，不另做尺寸切換；修改日期欄寬 190。另外把 `developmentLanguage` 設為 `zh-Hant`：原本 App 只有英文 localization，日期顯示為「Nov 8, 2026 at 1:43 PM」，系統選單也是英文；改後日期與 Finder 一致（例如「今天 下午2:14」），系統選單為繁體中文。
- 版本號改為 0.3.0。

---

## 4. 驗證結果

- `swift test`：117 個單元測試通過（Core 23、SSH 27、Session 43、Transfer 24），連跑 5 次穩定。Transfer 涵蓋路徑規則、`0444`、版本比對、metadata 重新載入、寫入失敗保留舊副本、LRU、清除、去重、取消（唯一等待者會取消下載；多位等待者只取消一位時繼續）、離線退回、權限錯誤不被快取掩蓋、資料夾、預取大小規則、選取移開即取消。
- `RUN_INTEGRATION=1 swift test`：24 個整合測試通過，新增 `PreviewLoader × Docker sshd`：保留檔名與副檔名、唯讀、未變更時不重新下載（inode 相同）、上傳新內容後取得新版、經由 symlink 資料夾預覽。
- 🤖 真實主機唯讀量測（臨時測試，未進版控；快取與信任清單放暫存位置，測完刪除）：

  | 主機 | 檔案 | 第一次（下載） | 預取完成後再次取得（5 次） |
  |---|---|---|---|
  | `linux-host` | `README.md`（312 B） | 9 ms | 2–10 ms |
  | `windows-host` | 文字檔（150 KB） | 362 ms | 32–55 ms |

  兩台都遠低於驗收標準的 1 秒。`windows-host` 的家目錄與下一層沒有 `.md` 檔，因此改用 `.txt`。
- App：Debug 建置 0 警告。
- 畫面本身（Quick Look 面板、QLMarkdown、載入中狀態、清單新尺寸）尚未經人工檢視，列入 🧑 驗收。
