# RemoteFinder

[English](README.md) | 繁體中文

RemoteFinder 是 macOS 原生 SFTP 檔案瀏覽器。它會從 `~/.ssh/config` 讀取已設定的主機別名，讓你開啟遠端資料夾、按空白鍵預覽檔案，並透過 Finder 拖放上下載。

## 功能

- 以欄位排序、麵包屑和瀏覽記錄在遠端目錄間移動，也能切換 Windows 主機的磁碟。
- 和 Finder 一樣，按 ⌘T 以標籤頁同時開啟多個資料夾或主機。同一台主機的標籤頁共用一條 SSH 連線。
- 在側邊欄釘選常用主機，或加入遠端資料夾捷徑。
- 用 Quick Look 預覽檔案，或雙擊用預設 App 開啟唯讀副本。
- 在 Finder 與 RemoteFinder 之間拖放檔案和資料夾。傳輸面板可查看進度、取消傳輸和重試失敗項目。
- 新增資料夾、重新命名、確認後刪除，以及複製遠端路徑。「在此開啟終端機」優先使用 Ghostty，未安裝時使用 macOS 的「終端機」。

## 使用條件

- macOS 26 或更新版本。
- 遠端主機須啟用 SFTP，且 `~/.ssh/config` 中的主機別名須能解析到可連線的位址、登入帳號與 `IdentityFile`。目前僅支援未設通關密語的 Ed25519 私鑰。
- 連線時會查核 `known_hosts`。首次遇到未知的主機金鑰時，請核對畫面上的指紋再信任。信任紀錄儲存在 RemoteFinder 專用的清單。

## 安裝

1. 從[最新版本](https://github.com/EggMaster0906/RemoteFinder/releases/latest)下載 DMG。
2. 開啟 DMG，將 RemoteFinder 拖到「應用程式」。
3. 開啟 RemoteFinder。App 採 ad-hoc 簽章，未經 Apple 公證，首次開啟時會被 macOS 阻擋。請到「系統設定 → 隱私權與安全性」，按「強制打開」。

## 從原始碼建置

開發環境使用 Xcode 27.3（Swift 6.3）和 XcodeGen。在儲存庫根目錄產生並開啟專案。

```sh
xcodegen generate
open RemoteFinder.xcodeproj
```

在 Xcode 選取 `RemoteFinder` scheme 並執行。若要打包安裝檔，在儲存庫根目錄執行 `./scripts/make-dmg.sh`。完成後，開啟 `build/RemoteFinder-<版本>.dmg`，將 App 拖到「應用程式」即可安裝。DMG 採 ad-hoc 簽章。

## 測試

從儲存庫根目錄執行單元測試。

```sh
(cd Packages/RemoteKit && swift test)
```

整合測試需要 Docker Compose。測試 SSH 伺服器只監聽 `127.0.0.1:2222`，並使用 `docker/keys/` 內由指令產生的測試金鑰。

```sh
./docker/setup.sh
docker compose -f docker/compose.yaml up -d --build
(cd Packages/RemoteKit && RUN_INTEGRATION=1 swift test)
docker compose -f docker/compose.yaml down
```

## 授權

RemoteFinder 採用 [MIT 授權](LICENSE)。使用的第三方軟體與其授權條款見 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt)。
