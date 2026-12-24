# ADR-0007｜Phase 4 實作紀錄：傳輸

- 日期：2026-12-17
- 狀態：Phase 4 完成，使用者已於 2026-12-17 驗收通過
- 相關：開發計畫 §3.4「TransferEngine」、§4 F9／F10／F12、§5 Phase 4、ADR-14、ADR-15

---

## 1. 模組與檔案

| 位置 | 內容 |
|---|---|
| `RemoteKitTransfer/TransferScheduler.swift` | 名額與優先權：`TransferPriority`（使用者操作 > Quick Look > 選取預取）、`SlotRequest`（可提高優先權）、並行上限 3＋Quick Look 保留名額 1 |
| `RemoteKitTransfer/TransferEngine.swift` | 下載佇列：加入、取消、全部取消、重試、清除；暫存後 atomic move、同名改名；進度與速度；重試時等待重連 |
| `RemoteKitTransfer/FolderPlan.swift` | 資料夾遞迴：先列出全部內容與總量，略過無法下載的項目並記錄原因 |
| `RemoteKitTransfer/TransferRecord.swift` | 面板顯示的一項傳輸（狀態、進度、速度、剩餘時間、略過的項目）、`SpeedMeter` |
| `RemoteKitTransfer/TransferListModel.swift` | `@MainActor @Observable`，傳輸面板的狀態與操作 |
| `RemoteKitTransfer/PreviewLoader.swift` | 預覽與預取改經同一個 `TransferScheduler` 取得名額 |
| `App/AppKitBridges/DragOutProvider.swift` | `NSFilePromiseProvider` 子類別與 delegate（拖到 Finder）、「下載」指令 |
| `App/Views/Transfer/TransferPanelView.swift` | 工具列傳輸按鈕（整體進度環）與 popover 面板 |
| `App/AppKitBridges/FileListTableView.swift` | 拖曳來源改為 file promise；右鍵選單新增「下載」 |
| `App/Commands.swift` | 檔案 › 下載；顯示方式 › 顯示傳輸（⌥⌘L） |

---

## 2. 設計決定

- **排程與傳輸分開。** `TransferScheduler` 只管名額與優先權，`TransferEngine`（使用者的下載）與 `PreviewLoader`（Quick Look、預取）共用同一個實例，§3.4 的優先權因此對兩者都成立。預取中的檔案被 Quick Look 要求時，`SlotRequest` 的優先權會提高；請求還沒排進佇列（仍在 `stat`）時也有效。
- **一個資料夾算一項傳輸**，佔一個名額；資料夾內以 4 個檔案並行下載（每個檔案本身仍是 ADR-14 的 16 筆並行 read）。總量在列出完成後才知道，列出期間面板顯示不定進度條，之後轉為確定進度條。
- **atomic move。** 暫存位置用 `FileManager.url(for: .itemReplacementDirectory, appropriateFor:)`，與目的地在同一磁碟，最後一步是 rename。資料夾整個在暫存位置重建，全部完成才搬到目的地，所以 Finder 不會看到下載一半的資料夾。取消或失敗時刪除暫存位置。
- **絕不覆寫。** 目的地已有同名項目時改名，規則同 Finder：`a 2.txt`、`a 2.tar.gz`、`folder 2`、`.bashrc 2`。
- **file promise 的完成通知**在這次下載結束時才呼叫（完成回傳 nil，失敗或取消回傳錯誤），不在開始下載時就回報。之後從面板重試仍寫到同一個位置。
- **斷線（F12）。** 傳輸中斷時以 `TransportError.connectionLost`／`timedOut`／`notConnected` 判斷，訊息統一為「與『主機』的連線中斷，恢復連線後可重試」，不自動重試。按「重試」時：主機已斷線就先連線；正在連線或重連中就等它完成（最多 20 秒）再開始。第一次嘗試不會替已斷線的主機發起連線（使用者可能是自己中斷的）。
- **略過而不中斷的項目**（顯示在完成狀態與說明文字）：非 UTF-8 檔名（ADR-14）、指向資料夾的 symlink（避免循環）、失效的 symlink、裝置檔等特殊項目、沒有權限讀取的子資料夾，以及在 Mac 上會被視為同名的項目（APFS 預設不分大小寫、不分 Unicode 正規化；保留依原始 bytes 排序在前的那一個）。指向檔案的 symlink 會下載其內容。

---

## 3. 與計畫書不同之處

- **Quick Look 有一個保留名額。** §3.4 寫「並行上限預設 3」與優先權順序。照字面實作時，3 個大檔下載會讓 Quick Look 等到其中一個結束，違反 §1「找到檔案 → 看到內容」不可被拖慢的原則。因此 Quick Look（含雙擊開啟）在一般名額滿時可以使用 1 個保留名額；預取不能使用。優先權順序不變。
- **傳輸面板是工具列按鈕＋popover**（同 Safari 的下載項目），不是 §3.1 草圖中固定在視窗裡的 `TransferPanelView` 區塊。有新的傳輸加入時自動打開；按鈕上的進度環顯示整體進度，有失敗項目時右上角有紅點。
- **新增「下載」指令**（檔案選單與右鍵選單），存到使用者的「下載項目」資料夾。計畫的 F9 只有拖曳；這個指令與拖曳走同一條路徑，也讓不方便拖曳時（或以背景操作工具測試時）可以下載。開發測試可用啟動參數 `-DownloadsFolder <路徑>` 改到暫存位置。
- **沒有「暫停」**：計畫未要求，取消即刪除暫存檔，重試從頭開始（續傳屬延後項目）。

---

## 4. 實作上遇到的坑

- **工具列 popover 會在內容更新時自己關掉。** 工具列按鈕的 body 只要因觀察的值改變而重算，AppKit 就會重建 toolbar item 並關閉已打開的 popover（並把 `isPresented` 設回 false）。結果是下載途中打開的面板，在下載完成那一刻消失。解法：按鈕本身不讀取任何會變的值，進度環與輔助說明放在獨立的子 view（`TransferIcon`）裡讀取 model。面板列高與底部按鈕也改成固定尺寸，避免完成時 popover 縮放。
- **由選單觸發時要延後打開 popover。** 在選單項目的 action 中直接設 `isPresented = true` 不一定出現；改為在 `ContentView` 觀察 `additions`，延後 0.2 秒再打開。
- `NSFilePromiseProvider` 子類別在 App target（預設 MainActor）中要標 `nonisolated`，否則 override 的 initializer 隔離不符。

---

## 5. 驗證結果

- `swift test`：151 個單元測試通過（Core 23、SSH 27、Session 54、Transfer 47；Transfer 由 24 增為 47）。新增：排程器的並行上限、優先權與先來後到、Quick Look 保留名額、預取不能用保留名額、等待中取消、提高優先權；下載到目的地、不覆寫、改名規則、資料夾遞迴（含空資料夾、symlink、非 UTF-8、循環連結、失效連結）、大小寫衝突、無權限子資料夾、取消刪除暫存、斷線失敗與重試、重試時自動連線、未連線立即失敗、資料夾整體失敗、佇列並行上限、全部取消與清除、更新串流、速度計算、預覽排在使用者下載之後但可被提高優先權；`TransferListModel` 的鏡像、新增計數、整體進度、取消／重試／清除。
- `RUN_INTEGRATION=1 swift test`：全數通過，其中新增 2 個——經由 symlink 下載 `data` 資料夾（Big5 檔名被略過、1 MB 檔案內容一致）、8 MB 檔案下載中目的地沒有檔案且觀察到部分進度。
- `RUN_INTEGRATION=1 RUN_DOCKER_PAUSE=1 swift test --filter TransferStallTests`：下載 256 MB 到約 80 MB 時 `docker pause`，約 2.2 秒後標記為「連線中斷」、目的地沒有殘留；`unpause` 後在主機仍為 `reconnecting(attempt: 1)` 時立即重試，等重連完成後下載成功、內容一致。
- 🤖 以 App 實際操作 `linux-host`（唯讀；下載目的地以 `-DownloadsFolder` 改到暫存位置，下載的檔案在系統暫存資料夾，不在專案內）：「檔案 › 下載」下載 25.4 MB 的 tar.gz 與 7 kB 的 Markdown，以及整個 `~/Downloads` 資料夾（4 個檔案）；位元組數正確；同名時依序改為 `… 2.tar.gz`、`… 3.tar.gz`、`… 2.md`。面板自動打開，完成後保持打開，顯示名稱、大小、「在 Finder 中顯示」、「全部完成」。
- 無法以背景操作工具驗證、列入 🧑 驗收：拖到 Finder（跨 App 拖放）、資料夾拖到側邊欄是否仍可用（拖曳來源改為 file promise 後）、拔網路測試、500 MB 速度比較。
- App：Debug 建置 0 警告。
