# ADR-0004｜Phase 2 實作紀錄：App 外殼與瀏覽

- 日期：2026-12-16
- 狀態：Phase 2 完成，使用者已於 2026-12-17 驗收通過
- 相關：開發計畫 §3.1、§4 F1–F5、F11、§5 Phase 2、ADR-10、ADR-12、ADR-15

---

## 1. 模組與檔案

| 位置 | 內容 |
|---|---|
| `RemoteKitCore/RemoteItem+Display.swift` | `permissionString`（`drwxr-xr-x`，含 setuid／setgid／sticky） |
| `RemoteKitSession/DirectoryListing.swift` | `BrowserRow`、`SortColumn`、`BrowserSortOrder`、排序與隱藏檔過濾 |
| `RemoteKitSession/NavigationHistory.swift` | 上一頁／下一頁 |
| `RemoteKitSession/BrowserModel.swift` | 一台主機的瀏覽狀態：連線觀察、列表、導航、選取、Windows 磁碟、非阻斷提示 |
| `RemoteKitSession/HostListModel.swift` | 側邊欄：alias、釘選（`UserDefaults`）、各主機的 `BrowserModel` |
| `App/` | SwiftUI 外殼、側邊欄、工具列與選單指令、對話框、`NSTableView` 清單（`FileListTableView`） |
| `scripts/make-dmg.sh` | `xcodebuild archive` → ad-hoc 簽章 → `build/RemoteFinder-<版本>.dmg` |

`BrowserModel`、`HostListModel` 是 `@MainActor @Observable`，放在 RemoteKit 而非 `App/ViewModels/`：依 §7「邏輯放 RemoteKit」，讓導航、排序、重連後回到原路徑等行為都能用 `swift test` 驗證。App target 只剩呈現與 AppKit 橋接。

---

## 2. 與計畫書不同之處

- **`SessionManager.session(for:)`、`aliases()` 改為 `nonisolated`**（內部改用 `Mutex`），並新增 `knownPlatform(for:)`。語意不變（同一 alias 仍回傳同一個 `HostSession`），只是讓 UI 能同步取得，不必為了建立瀏覽狀態而進入 async 流程。
- **麵包屑放在視窗內容底部的路徑列**，不放工具列。HIG 規定路徑控制項放在視窗內容中、不放在工具列或狀態列（`path-controls.md › Best practices`），位置與 Finder 的路徑列相同。根目錄以主機名稱表示（同 Finder 以磁碟名稱表示根目錄）。
- **點選側邊欄的主機即連線**（§1「點進去像 Finder 一樣瀏覽」）。啟動時不自動連線，也不還原上次的主機，避免一開 App 就跳出指紋確認（`alerts.md › Best practices`：避免在啟動時顯示警告）。
- **單一視窗**（SwiftUI `Window`）。計畫未要求多視窗；每台主機的瀏覽位置在切換主機時保留。
- **隱藏檔只看名稱是否以 `.` 開頭**。SFTP 不提供 Windows 的「隱藏」屬性，Windows 主機上只有 `.` 開頭的項目會被隱藏。
- **雙擊檔案目前只會發出提示音**：F8（以預設 App 開啟）屬 Phase 3。
- **App target 設定 `SWIFT_DEFAULT_ACTOR_ISOLATION: MainActor`**，UI 程式碼預設在主執行緒，沒有使用 `DispatchQueue`。
- **Docker 測試映像新增 `/opt/many`（10,000 個空檔案）**，放在家目錄之外，不影響既有測試對家目錄的預期。
- 清單第 2–7 項的 UI 彼此相依（工具列、選單、對話框、清單互相參照），拆開會產生無法建置的 commit，因此 RemoteKit 模型與 App UI 各一個 commit，UI 的 6 個核取方塊在同一個 commit 勾選。

---

## 3. UI 設計決策（依 apple-design skill 的 HIG 準則）

| 決策 | 依據 |
|---|---|
| 工具列分三組以內：最左為上一頁／下一頁（`ControlGroup` navigation 樣式），右側為磁碟選單（僅 Windows）、隱藏檔切換、重新整理 | `toolbars.md › Item groupings`：導航放 leading edge、群組最多三組 |
| 工具列每一項都有選單列指令：「顯示方式」加入隱藏檔與重新整理；新增「前往」「主機」兩個選單 | `toolbars.md › Desktop`：工具列項目必須也能從選單列執行 |
| 視窗標題為目前資料夾名稱、副標題為主機 alias，不以 App 名稱當標題 | `toolbars.md › Titles` |
| 清單：可點欄位標題排序、可調整與重排欄寬（自動保存）、交錯列底色、檔名中間截斷保留副檔名、資料夾一律在前 | `lists-and-tables.md › Desktop`、`› Content` |
| 側邊欄兩組（釘選／主機）、SF Symbols 圖示、可隱藏（`SidebarCommands`）、底部沒有放重要操作 | `sidebars.md › Best practices`、`› Desktop` |
| 連線燈號以形狀＋顏色＋說明文字表達（綠點、轉圈、問號、三角形、盾牌），並提供 VoiceOver 的 `accessibilityValue` | `accessibility.md`：不只靠顏色傳達資訊 |
| 列表錯誤以清單上方的橫幅呈現（可重試、可關閉），保留原本的內容與位置；重連中也以橫幅提示 | `feedback.md`、`alerts.md`：狀態回饋融入介面，警告只用在需要行動的重要情況 |
| 指紋確認為 sheet：標題直接描述情況，按鈕為「取消」與「信任並連線」，**沒有預設按鈕**，Esc 取消；指紋可選取與拷貝 | `alerts.md › Content`、`› Buttons`：避免使用者不讀內容就按 Return |
| 金鑰不符只顯示說明，不提供任何連線按鈕 | §3.4 |
| 空資料夾、只有隱藏項目的資料夾、未選取主機、`~/.ssh/config` 沒有主機時都有對應的空狀態與下一步 | `writing.md`：空畫面應引導下一步 |
| 回到上一層時自動選取剛才所在的子資料夾 | Finder 的既有行為（`design-principles.md` Familiarity） |

刻意保持安靜的實用工具外觀：色彩只用系統語意色與狀態色，沒有自訂品牌色或背景；可辨識性來自 Finder 式的路徑列與以主機為根的麵包屑。

---

## 4. 驗證結果

- `swift test`：93 個單元測試通過（Core 23、SSH 27、Session 43），連跑 5 次穩定。
- `RUN_INTEGRATION=1 swift test`：22 個整合測試通過，新增 `BrowserModel × Docker sshd`：家目錄、非 UTF-8 檔名停用、symlink 資料夾、權限不足與不存在的提示、回上層選取，以及 10,000 筆目錄。
- **10,000 筆效能**（Docker）：列出＋排序 0.16 秒；切換排序方向 0.085 秒（主執行緒）。`NSTableView` 捲動在 Phase 0 S3 已驗證。
- App：Debug 與 Release 建置 0 警告；DMG 含 `/Applications` 捷徑、universal（arm64＋x86_64）、ad-hoc 簽章、最低系統 26.0。
- 🤖 真實主機唯讀檢查（臨時測試，未進版控；信任清單放暫存位置）：
  - `linux-host`：家目錄 `/home/alice` 61 項（顯示 21、隱藏 40）；回上層選取 `alice`；`/root` 顯示「沒有權限：/root」且位置不變；`/usr/bin` 1,752 項
  - `windows-host`：`C:\Users\admin` 55 項（顯示 37）；麵包屑 `/ › C:\ › C:\Users › C:\Users\admin`；磁碟選單列出 `C:`；根目錄只有 `C:`；切換到 `D:` 顯示「找不到檔案或資料夾：D:\」且位置不變
- 畫面本身（版面、鍵盤操作、對話框）尚未經人工檢視，列入 🧑 驗收。
