# ADR-0006｜Phase 3.5 實作紀錄：側邊欄快速連結

- 日期：2026-12-17
- 狀態：Phase 3.5 完成，使用者已於 2026-12-17 驗收通過
- 相關：開發計畫 §3.4「側邊欄快速連結」、§4 F19、§5 Phase 3.5、ADR-16

---

## 1. 模組與檔案

| 位置 | 內容 |
|---|---|
| `RemoteKitSession/SidebarFolders.swift` | `SidebarFolder`、`StandardFolderDetector`（XDG、Windows／OneDrive）、`SidebarHostRecord`、`JSONSidebarStore` |
| `RemoteKitSession/HostListModel.swift` | 各主機的資料夾清單、加入／移除、展開狀態、連線後偵測、點選即前往 |
| `RemoteKitSession/BrowserModel.swift` | `navigate(to:)`（未連線時先連線）、`onConnected`、`sidebarCandidates`、`addToSidebar(_:)` |
| `App/Views/Sidebar/HostSidebarView.swift` | 主機列可展開、資料夾列、反白跟隨目前路徑、拖放目標 |
| `App/AppKitBridges/FileListTableView.swift` | 資料夾拖曳來源、右鍵選單（打開、加入側邊欄） |
| `App/Commands.swift` | 檔案 › 加入側邊欄（⌃⌘T） |

---

## 2. 與計畫書不同之處

- **OneDrive 判斷採存在與否。** 計畫寫「若被 OneDrive 重新導向則改用該位置」，但真正的導向設定在 Windows 登錄檔，SFTP 讀不到。實作為：一般位置（`<家目錄>\Desktop`）存在就用它，不存在才用 `<家目錄>\OneDrive\Desktop`。被導向但舊資料夾仍存在時，會列出舊資料夾。
- **連線（含重連）成功後都會重新偵測。** 結果與上次相同時不寫檔。第一次偵測到時自動展開，讓使用者看見。
- **側邊欄點選資料夾、該資料夾不存在時**：首次連線退回家目錄，並保留「找不到」的提示（原本導航到別處會清掉錯誤提示，這裡刻意保留，讓使用者知道為何停在家目錄）；已連線時停在原處並顯示提示。
- **新增檔案清單的右鍵選單**，目前只有「打開」與「加入側邊欄」；Phase 5 的檔案操作會再擴充。右鍵點在選取範圍內時作用於整個選取，否則只作用於點到的那一列（同 Finder）。
- **拖曳只在 App 內部生效**：資料夾只能拖到同一台主機上。拖到 Finder 下載屬 Phase 4，屆時拖曳來源會改為 file promise 並保留這個 App 內部型別。
- **點選已選取的主機列不會導航**；主機列只在目前路徑不屬於任何資料夾項目時反白。

---

## 3. 驗證結果

- `swift test`：128 個單元測試通過（Core 23、SSH 27、Session 54、Transfer 24）。新增：XDG 解析與 `$HOME`／絕對路徑、XDG 位置不存在時退回英文名稱、指向家目錄的 XDG 值不採用、macOS 英文名稱、Windows 一般位置優先於 OneDrive、同名檔案不算資料夾、非 UTF-8 路徑保存後可還原、連線後偵測並首次展開、加入／重複加入／移除／重新加入／重開後保留、未連線時點選先連線再前往、資料夾不存在時退回家目錄並保留提示、「加入側邊欄」的對象。
- `RUN_INTEGRATION=1 swift test`：24 個整合測試通過（本階段沒有新增；Docker 測試帳號沒有常用資料夾）。
- 🤖 以 App 實際操作（唯讀；只連線、列出、`stat`、讀取 `user-dirs.dirs`）：
  - `linux-host`：偵測到 `alice`、桌面、文件、下載（`~/Desktop` 等英文名稱）；點「下載」進入 `~/Downloads` 並反白；選取資料夾後「檔案 › 加入側邊欄」、把資料夾拖到主機上都能加入；結束 App 再開啟後，偵測結果與加入的資料夾都還在，未連線時點加入的資料夾會自動連線並進入。
  - `windows-host`：偵測到 `admin`、桌面、文件、下載。
  - 實測時發現 App 沒有接上 `JSONSidebarStore`（用的是記憶體內的預設值，重開就會消失），已修正並重新驗證。測試時加入的資料夾已從 `sidebar.json` 移除，保留偵測結果。
- App：Debug 建置 0 警告。
- 右鍵選單與「從側邊欄移除」無法以背景操作工具驗證（右鍵會搶走前景），移除邏輯由單元測試涵蓋，畫面列入 🧑 驗收。
