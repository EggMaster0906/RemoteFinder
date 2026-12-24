# Phase 0｜與 Codex 的技術討論紀錄

- 日期：2026-12-16
- 工具：`codex exec`（codex-cli 0.177.3），模型 `gpt-6.2-sol`，思考強度 `high`，`--sandbox read-only --ephemeral`
- 呼叫方式：

```bash
codex exec -m gpt-6.2-sol -c model_reasoning_effort="high" -s read-only --ephemeral \
  -o <回覆檔> - < <問題檔>
```

> `codex exec` 沒有專用的思考強度旗標，以 `-c model_reasoning_effort="high"` 指定（`--remote` 的說明文字也使用同一個鍵）。
> 回覆中的原始碼連結指向 `Packages/RemoteKit/.build/checkouts/`（SwiftPM 下載的相依原始碼，不進版控），需先 `swift build` 才看得到。

---

## 第 1 輪：Citadel 的檔名編碼、host key 協商與 pipelining

### 起因

S1 驗證 Citadel 0.12.0 可正常連線三種主機後，閱讀原始碼時發現三個會影響 Phase 1 設計的問題：Citadel 以 `String` 收送檔名（非 UTF-8 會失真）、NIOSSH 的 host key 演算法順序寫死、`SFTPFile.read` 沒有 pipelining。

### 問題（Claude → Codex）

你是資深 Swift / SSH 工程師，請以台灣繁體中文回答，協助評估一個 macOS SFTP 檔案瀏覽器的技術決策。這是唯讀諮詢，請不要修改任何檔案。

## 背景
- 專案：RemoteFinder（計畫書 docs/DEVELOPMENT_PLAN.md，§3.3 核心型別、§9 ADR）
- 傳輸層採 Citadel 0.12.0（exact 鎖定），原始碼在 Packages/RemoteKit/.build/checkouts/Citadel；底層 Joannis/swift-nio-ssh 0.3.5。
- 計畫要求：檔名以 `RemoteName { raw: Data }` 保存原始 bytes（相容 Big5 等非 UTF-8 檔名），遠端路徑一律用 `RemotePath`，不得字串拼接。
- Phase 0 spike 已驗證：Citadel 可連 Docker OpenSSH、Ubuntu 24.04、Win32-OpenSSH（Windows 路徑 `/C:/Users/admin`，根目錄 `/` 只列出存在的磁碟），realpath/list/stat/read/write/mkdir 皆正常，UTF-8 中文檔名可往返。

## 發現的問題
1. Citadel 的 SFTP API 全部以 `String` 收送路徑與檔名（`SFTPPathComponent.filename: String`、`openFile(filePath: String)`），解析時用 NIO `ByteBuffer.getString` → `String(decoding:as:UTF8.self)`，非 UTF-8 bytes 會被替換成 U+FFFD，無法還原，也就無法再對該檔案做任何操作。`SSHClient` 的 session / NIOSSHHandler 不公開，但有 `SSHClient.connect(on: Channel, settings:)`。
2. swift-nio-ssh 的 client host key 演算法是靜態清單 `["ssh-ed25519","ecdsa-sha2-nistp384","ecdsa-sha2-nistp256","ecdsa-sha2-nistp521"] + 自訂註冊`，無法像 OpenSSH 一樣依 known_hosts 已有的 key 類型調整偏好順序。
3. Citadel `SFTPFile.read(from:length:)` 一次只送一個請求並等待回覆（沒有 pipelining），對 VPN 遠端高延遲下載吞吐量可能不足（計畫風險 R5，Phase 4 要求 ≥ 系統 sftp 的 70%）。

## 請回答
A. 針對問題 1，比較這些選項並給出明確建議（含 Phase 1 該怎麼定義 `SFTPTransport` 介面以保留彈性）：
   (a) 接受限制：非 UTF-8 檔名顯示為替代字元並標示「無法操作」，其餘照用 Citadel；
   (b) 只用 Citadel/NIOSSH 建 SSH 連線，自己在 NIOSSH 的 subsystem channel 上實作 SFTP v3 封包編解碼（bytes 原樣保存）；
   (c) 直接走 ADR-3：`ssh -s <alias> sftp` 子程序＋自寫 SFTP v3 codec；
   (d) fork/patch Citadel（計畫傾向避免）。
   請估計 (b) 的工作量與風險，以及 (b) 是否能順便解決問題 3（pipelining）。請實際閱讀 Citadel 與 swift-nio-ssh 原始碼確認 (b) 可行（例如能否不經 Citadel 自建 NIOSSHHandler 並開 subsystem channel）。
B. 問題 2 對「已知主機只有其他類型 key → 未知附警告」規則的實際影響，以及是否有低成本的方法讓 client 依 known_hosts 調整 host key 演算法偏好。
C. 問題 3：在不改 Citadel 的前提下，能否用多個並行 `read` 請求（多個 Task 對同一個 SFTPFile 送不同 offset）達到 pipelining？請查看 SFTPClient 的 request id / 回應分派實作確認是否安全。
D. 其他你在原始碼中注意到、對本專案有影響的坑（例如 listDirectory 會先 realpath 迴圈、錯誤型別、keepalive、連線中斷偵測）。

回答請精簡、條列，每點附原始碼位置（檔案:行號）作為依據。

### 回覆（Codex，消耗約 100k tokens）

**建議 Phase 1 採 (b)：保留 Citadel 的 ed25519 金鑰載入與認證，直接用 NIOSSH 建立 SSH 連線，自行實作保留原始 bytes 的 SFTP v3。** 這能履行 `RemoteName.raw` 的要求，也能在同一通道做 pipelining。Host key 演算法排序仍受 NIOSSH 0.3.5 限制，建議先沿用 §3.4 的驗證規則。這是對鎖定版本的唯讀原始碼審查，未修改檔案、連線或實測吞吐量。 [DEVELOPMENT_PLAN.md:150](docs/DEVELOPMENT_PLAN.md:150) · [SSHAuthenticationMethod.swift:50](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SSHAuthenticationMethod.swift:50) · [SSHKeyExchangeStateMachine.swift:480](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Key Exchange/SSHKeyExchangeStateMachine.swift:480>)

### A｜選型與 Phase 1 介面

- **(a) 僅適合暫時瀏覽。** `NAME` 經 `readSSHString()` 和 NIO `getString()` 做容錯 UTF-8 解碼。不同原始名稱可能變成同一個 `String`，合法檔名也可能本來就含 `�`。保守停用所有含 `�` 的項目會誤擋合法檔名，反過來把解碼後的名字送回去則可能指到另一個檔案。 [SFTPMessageParser.swift:283](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessageParser.swift:283) · [ByteBufferHelpers.swift:128](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/ByteBufferHelpers.swift:128) · [ByteBuffer-aux.swift:254](Packages/RemoteKit/.build/checkouts/swift-nio/Sources/NIOCore/ByteBuffer-aux.swift:254)
- **(b) 可直接走公開 API。** 用 `ClientBootstrap` 裝 `NIOSSHHandler(role: .client(...))`，接上專案自己的 host key 驗證 delegate。認證成功後，在 event loop 呼叫 `createChannel(..., channelType: .session)`，送 `SubsystemRequest(subsystem: "sftp", wantReply: true)`。收到 `ChannelSuccessEvent` 再送 `INIT`，收到 `VERSION` 才開始收送請求。`triggerUserOutboundEvent` 的 promise 只代表送出，伺服器回覆走獨立事件。也可保留 parent `Channel`，經 `SSHClient.connect(on:settings:)` 後從 pipeline 取 handler，但該入口會呼叫同步 pipeline API，有 event loop 限制。直接建 NIOSSH 較容易掌握生命週期。 [NIOSSHHandler.swift:69](Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/NIOSSHHandler.swift:69) · [NIOSSHHandler.swift:242](Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/NIOSSHHandler.swift:242) · [SSHChildChannel.swift:836](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Child Channels/SSHChildChannel.swift:836>) · [SSHChildChannel.swift:957](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Child Channels/SSHChildChannel.swift:957>) · [Client.swift:171](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/Client.swift:171) · [ClientSession.swift:185](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/ClientSession.swift:185)
- **(b) 估計 1–2 人日做可行性驗證，5–10 人日完成 Phase 1 transport 與整合測試，含前述驗證。** 先做 `INIT/VERSION` 和 `list → stat → read` 的非 UTF-8 往返，再補齊操作。主要風險是封包拆併與長度上限、`STATUS/EOF`、handle 回收，以及逾時或斷線時結清在途請求。以有上限的 request ID 對照表即可支援 pipelining，效能仍須依 Phase 4 的 500 MB、系統 `sftp` 70% 門檻實測。 [SFTPMessageParser.swift:6](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessageParser.swift:6) · [SFTPClient.swift:87](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:87) · [DEVELOPMENT_PLAN.md:375](docs/DEVELOPMENT_PLAN.md:375) · [SFTP v3 草案 §7](https://www.ietf.org/archive/id/draft-ietf-secsh-filexfer-02.txt)
- **(c) 保留為第二選擇。** `ssh -s <alias> sftp` 可共用上述 codec，並沿用 OpenSSH 的 known_hosts 排序。額外成本在子程序、pipes、stderr、取消，以及如何接回 App 的指紋確認流程。要符合 `~/.ssh` 唯讀，至少明確指定 `StrictHostKeyChecking=yes`、`UpdateHostKeys=no`、`CheckHostIP=no`，讀取使用者與 App 的信任清單，未知 key 由 App 確認後寫入自有清單。 [DEVELOPMENT_PLAN.md:486](docs/DEVELOPMENT_PLAN.md:486) · [OpenSSH `ssh_config(5)`](https://man.openbsd.org/ssh_config)
- **(d) 不建議 fork Citadel。** 修正範圍涵蓋 `NAME/REALPATH` 的解析、所有路徑欄位的序列化，以及公開 API。只改 decoder 無法讓後續 `OPEN`、`STAT`、`RENAME` 送出原始 bytes，且版本鎖定後得自行維護這套介面。 [SFTPMessageParser.swift:283](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessageParser.swift:283) · [SFTPSerializer.swift:22](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPSerializer.swift:22) · [SFTPSerializer.swift:128](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPSerializer.swift:128)
- **Phase 1 介面。** 保留 `SFTPTransport: Sendable`，將草案改為 `realpath(_ path: RemotePath) async throws -> RemotePath`，另以 `homeDirectory() async throws -> RemotePath` 表達 `REALPATH "."`。線上路徑由 `RemotePath` 編成 bytes，`displayString` 只供顯示。保留小範圍 `read` 和整檔 `download`，讓後者在 transport 內重用同一個 handle 並控制並行數。公開介面只用專案型別與 `Data`，並定義逾時、取消及斷線錯誤，供 `SessionManager` 和 mock 共用。這項簽名與 Phase 1 adapter 的變更應依 §7 先確認。 [DEVELOPMENT_PLAN.md:155](docs/DEVELOPMENT_PLAN.md:155) · [DEVELOPMENT_PLAN.md:191](docs/DEVELOPMENT_PLAN.md:191) · [DEVELOPMENT_PLAN.md:425](docs/DEVELOPMENT_PLAN.md:425)

### B｜Host key 協商

- **固定排序會多出指紋確認。** 例如伺服器有 ed25519 和 P-256，known_hosts 只記得 P-256，NIOSSH 仍先選 ed25519，走「未知（附警告）」。若 ed25519 已有紀錄但內容不符，必須拒絕，即使 P-256 仍相符。若雙方完全沒有共同演算法，會在驗證 callback 之前就協商失敗。 [SSHKeyExchangeStateMachine.swift:251](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Key Exchange/SSHKeyExchangeStateMachine.swift:251>) · [SSHKeyExchangeStateMachine.swift:381](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Key Exchange/SSHKeyExchangeStateMachine.swift:381>) · [SSHKeyExchangeStateMachine.swift:522](<Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/Key Exchange/SSHKeyExchangeStateMachine.swift:522>) · [HostKeyPolicy.swift:52](Packages/RemoteKit/Sources/spike-cli/HostKeyPolicy.swift:52)
- **現版沒有低成本的逐主機排序 API。** `keyExchangeAlgorithms` 控制 KEX，Citadel 的 `publicKeyAlgorihtms.replace` 也只做全域註冊，自訂演算法排在內建清單後。若逐主機排序成為硬需求，(c) 可直接沿用 OpenSSH 的預設偏好。留在 (b) 則需要 NIOSSH 提供逐連線的 host key 排序設定。 [SSHClientConfiguration.swift:16](Packages/RemoteKit/.build/checkouts/swift-nio-ssh/Sources/NIOSSH/SSHClientConfiguration.swift:16) · [Client.swift:44](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/Client.swift:44) · [OpenSSH `sshconnect2.c:221`](https://github.com/openssh/openssh-portable/blob/V_10_2_P1/sshconnect2.c#L221-L242)

### C｜不改 Citadel 能否並行 `read`

- **能，請求分派本身支援同一 handle 多筆在途讀取。** 每次 `read` 帶自己的 offset，沒有共用讀取游標。request ID 由鎖保護，`sendRequest` 在 event loop 先登記 promise 再送出，回覆依 ID 取出 promise，亂序回覆也能正確配對。ID 回繞時的碰撞只有 `assert`，適合一般有界下載，但程式沒有完整的回繞防護。 [SFTPFile.swift:127](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPFile.swift:127) · [SFTPClient.swift:14](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:14) · [SFTPClient.swift:87](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:87) · [SFTPClientInboundHandler.swift:27](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClientInboundHandler.swift:27)
- **Swift 6 的 handle 生命週期需要另外管。** `SFTPFile` 未宣告 `Sendable`，`close()` 會改寫 `isActive`。把 handle 留在 adapter 內，使用有界的並行讀取，依 offset 寫入，補讀短回覆留下的區間，等在途讀取結清再關 handle。取消 `Task` 不會中止底層 `Future.get()`，因此須有逾時及能解除等待的通道清理路徑。 [SFTPFile.swift:6](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPFile.swift:6) · [SFTPFile.swift:256](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPFile.swift:256) · [AsyncAwaitSupport.swift:82](Packages/RemoteKit/.build/checkouts/swift-nio/Sources/NIOCore/AsyncAwaitSupport.swift:82) · [SFTP v3 草案 §6.4](https://www.ietf.org/archive/id/draft-ietf-secsh-filexfer-02.txt)

### D｜其他會影響專案的坑

- **目錄列表。** `listDirectory` 在 `OPENDIR` 前反覆 `REALPATH` 到字串相等，迴圈沒有上限。`READDIR` 結束後也沒有送 `CLOSE` 回收目錄 handle。自寫版可直接 `OPENDIR`，明確辨認 EOF，並在成功或出錯後回收 handle。 [SFTPClient.swift:151](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:151)
- **錯誤與檔案屬性。** 伺服器的拒絕回覆通常直接拋 `SFTPMessage.Status`，adapter 應依 `errorCode` 映射繁中錯誤。另 `SFTPFile.readAttributes()` 實際送路徑 `STAT`。檔案在下載途中若被重新命名或替換，按路徑查到的屬性可能與已開啟的 handle 不同，自寫版可用 `FSTAT`。 [SFTPClientInboundHandler.swift:27](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClientInboundHandler.swift:27) · [SFTPMessage.swift:303](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessage.swift:303) · [SFTPFile.swift:62](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPFile.swift:62)
- **Keepalive 與斷線。** `onDisconnect` 由 SSH parent 的 `closeFuture` 觸發，SFTP 子通道另有自己的關閉處理。一般請求沒有截止時間，`openSFTP` 的 15 秒檢查也在等待 `VERSION` 前就標記成功。VPN 斷流時，讓 `SessionManager` 對輕量 `stat` 設截止時間、監看兩層通道，並負責退避重連。Citadel 的 `.always` 失敗後會立即再試。 [Client.swift:322](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/Client.swift:322) · [SFTPClient.swift:57](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:57) · [SFTPClient.swift:87](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:87) · [SFTPClient.swift:535](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:535)

### Claude 的查證

- 自行閱讀 `SFTPClient.listDirectory`（`SFTPClient.swift:151`）：確認 realpath 迴圈沒有上限，READDIR 結束後沒有 CLOSE 目錄 handle。
- 自行閱讀 `sendRequest`（`SFTPClient.swift:87`）與 `SFTPClientInboundHandler`（`:20-50`）：確認回應依 request ID 從字典取出 promise，支援多筆在途請求。
- **實測 C 點**：在 `spike-cli` 加入 `getp`（同一 handle 維持 N 筆在途 read），結果見第 2 輪後的「實測補充」。

---

## 第 2 輪：挑戰「自寫 SFTP codec」的建議

### 起因

第 1 輪 Codex 建議 (b)：只用 NIOSSH 建連線、自寫 SFTP v3 codec。這等於推翻 ADR-2 的核心（Citadel 負責 SFTP），工作量 5–10 人日。Claude 認為在本專案的主機組合下，非 UTF-8 檔名的實際機率很低，於是提出反方論點與折衷方案 (a′)。

### 問題（Claude → Codex）

延續上一輪討論（你建議 Phase 1 採 (b)：NIOSSH 直連＋自寫保留 bytes 的 SFTP v3 codec）。請以台灣繁體中文回答，唯讀諮詢，不要修改檔案。我想挑戰這個建議，請針對以下反方論點給出判斷：

1. 使用情境：個人工具，主機只有 Ubuntu（使用者自己的檔案，幾乎都是 UTF-8）、Windows（Win32-OpenSSH）、日後一台 Mac。Win32-OpenSSH 從 UTF-16 轉成 UTF-8 送出，檔名必然是合法 UTF-8（除了極罕見的落單 surrogate），macOS 也是 UTF-8。非 UTF-8 檔名只可能出現在 Ubuntu 上的舊編碼檔案（例如從 Big5 時代 zip 解出來的檔案）。計畫書的 R7 談的是 CP950「檔案內容」，不是檔名。
2. 折衷方案 (a')：Phase 1 繼續用 Citadel，但 `SFTPTransport` 介面一律以 `RemotePath`／`RemoteName(raw: Data)` 為準；Citadel adapter 收到含 U+FFFD 的名稱時標記為「名稱無法無損解碼」並停用操作（接受你指出的誤擋合法含 U+FFFD 檔名的極小風險）；pipelining 用你在 C 點確認可行的「同一 handle 多筆並行 read」。日後真的遇到需要時，再以 (b) 替換 adapter，介面不變。
3. (b) 估 5–10 人日，相當於整個 Phase 1 時程的大部分；而且自寫 codec 等於自己維護一份 SFTP client，安全與正確性風險落在本專案。ADR-2 選 Citadel 的理由之一正是不想自己維護協定層。

請回答：
A. (a') 在正確性上有沒有致命缺陷（例如：U+FFFD 判斷以外，Citadel 對 UTF-8 合法名稱的往返是否還有其他失真，像 NFC/NFD 正規化、長度計算、`Name.path` 用 "/" join 的問題）？請查原始碼確認。
B. 在上述使用情境下，你會維持 (b) 還是改推 (a')？請給明確結論與「何時應從 (a') 升級到 (b)」的觸發條件。
C. 若採 (a')，Phase 1 的 `SFTPTransport` 介面草案（Swift 簽名）請給一份最小版本，確保日後換 (b) 不需改介面。
精簡條列，附原始碼位置。

### 回覆（Codex，消耗約 79k tokens）

**我改推 (a′)。Phase 1 繼續用 Citadel 0.12.0，但停用含 U+FFFD 的清單項目之外，還要處理 Citadel 列目錄時內建的 `REALPATH`。**

### A. 正確性

- **合法 UTF-8 檔名可以逐 byte 往返。** `NAME` parser 分別解碼 `filename` 和 `longname`，底層用 `String(decoding:as: UTF8.self)`。送出時 SwiftNIO 寫入 `string.utf8`，Citadel 用 writer index 差值填入 byte 長度。這條路徑保留 NFC／NFD 的原始編碼。Swift `String` 比較會把 canonical equivalent 的名稱視為相等，所以項目身分、去重與路徑鍵都應使用 `RemoteName.raw`。 [NAME parser](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessageParser.swift:283) · [長度編解碼](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/ByteBufferHelpers.swift:121) · [SwiftNIO 寫入](Packages/RemoteKit/.build/checkouts/swift-nio/Sources/NIOCore/ByteBuffer-aux.swift:218) · [SwiftNIO 解碼](Packages/RemoteKit/.build/checkouts/swift-nio/Sources/NIOCore/ByteBuffer-aux.swift:254) · [Swift 字串比較](https://developer.apple.com/documentation/swift/string)
- **`Name.path` 的 `/` join 在單筆 `REALPATH` 回應下會保留原字串。** SFTP v3 規定這個回應只有一個完整路徑。`READDIR` 則要逐筆取 `components[].filename`。真正的缺口是 `listDirectory` 會反覆把解碼後的 `REALPATH` 結果送回伺服器。合法 UTF-8 的 symlink 若指向含非 UTF-8 路徑成分的目錄，可能在清單回來前就走錯目錄。先用 `getRealPath` 檢查完整結果，遇到 U+FFFD 就失敗，其餘傳入已解析的絕對路徑。這能擋住固定路徑的案例，仍有兩次解析間路徑被替換的競態。Citadel 的目錄列表也沒有送 `CLOSE`，建議用短生命週期的 SFTP 子通道回收目錄 handle。 [Name.path](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/SFTPMessage.swift:481) · [listDirectory](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClient.swift:151) · [SFTP v3 §6.11](https://datatracker.ietf.org/doc/html/draft-ietf-secsh-filexfer-02#section-6.11)
- **U+FFFD 要以 Unicode scalar 檢查。** 一旦出現，就只保留顯示文字，因為 Citadel 已經無法區分合法的 U+FFFD 和解碼時補入的 U+FFFD。所有送出的路徑也要在 adapter 邊界嚴格驗證 UTF-8，`rename` 的來源和目的都要驗。 [SwiftNIO 解碼](Packages/RemoteKit/.build/checkouts/swift-nio/Sources/NIOCore/ByteBuffer-aux.swift:254)

### B. 採用與升級條件

現有 spike 已確認 Ubuntu 和 Windows 的中文檔名可上傳、列出、下載。Win32-OpenSSH 的轉換使用 `CP_UTF8`，一般 APFS 檔名也要求合法 UTF-8。R7 指的是 CP950 **檔案內容**的預覽。以這個使用範圍，維持 ADR-2，省下自寫協定層的工期和後續維護成本。同一 handle 的 `READ` 有各自的 offset 和 request ID，回應也按 ID 配對，足以做有上限的 pipelining。`SFTPFile` 未宣告 `Sendable`，Swift 6 的隔離與關閉時序仍要在實作時驗證。 [Spike 紀錄](docs/ADR/0001-phase0-spike.md:37) · [Win32 轉碼原始碼](https://github.com/PowerShell/openssh-portable/blob/latestw_all/contrib/win32/win32compat/utf.c#L49-L59) · [Apple APFS 文件](https://developer.apple.com/library/archive/documentation/FileManagement/Conceptual/APFS_Guide/FAQ/FAQ.html) · [R7](docs/DEVELOPMENT_PLAN.md:468) · [READ](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPFile.swift:127) · [回應配對](Packages/RemoteKit/.build/checkouts/Citadel/Sources/Citadel/SFTP/Client/SFTPClientInboundHandler.swift:27)

以下任一條件成立，就升級到 (b)：

- 有實際要操作的非 UTF-8 路徑，或合法含 U+FFFD 的檔名被擋，而伺服器仍會在線上送出可辨識的原始 bytes。若伺服器端已經替換字元，換 client 也無法還原。
- 必用主機可重現 Citadel 在 SFTP 層列錯目錄、拒絕必要操作，或無法可靠處理目錄 handle，且 adapter 層無法補救。
- 同主機、同網路、同檔案下，調整 chunk 大小及並行讀取數後，500 MB 下載仍低於系統 `sftp` 的 70%，且瓶頸確認在 Citadel 的 SFTP 層。 [Phase 4 驗收](docs/DEVELOPMENT_PLAN.md:375)

### C. Phase 1 最小介面

沿用計畫書的操作集合。`RemotePath` 加上可表示 `.` 的 `.currentDirectory`，供首次 `realpath` 偵測平台。清單中無法定址的項目只帶顯示名稱，其餘 `RemoteItem` 的 `RemoteName.raw` 都保證是原始 bytes。日後 (b) 能直接把這些項目回傳為 `.item`，兩種 adapter 的 handle、chunk 大小與並行策略都留在 `download` 內部。 [計畫書介面草案](docs/DEVELOPMENT_PLAN.md:191)

```swift
import Foundation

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
                  progress: @Sendable (UInt64) -> Void) async throws
    func upload(_ local: URL, to path: RemotePath,
                progress: @Sendable (UInt64) -> Void) async throws

    func makeDirectory(_ path: RemotePath) async throws
    func rename(_ from: RemotePath, to: RemotePath) async throws
    func removeFile(_ path: RemotePath) async throws
    func removeDirectory(_ path: RemotePath) async throws
}
```

---

## 實測補充：Citadel 並行 read（pipelining）

為驗證第 1 輪 C 點與第 2 輪「pipelining 可在 Citadel 上完成」的判斷，在 `spike-cli` 加入 `getp` 指令：同一個 `SFTPFile` handle 以 `TaskGroup` 維持 N 筆在途 `read`（每筆 32 KiB），依 offset 寫入，短回覆會補讀。release 建置，20 MiB 隨機檔：

| 目標 | 方式 | 時間 | 速度 | 與系統 `sftp` 相比 |
|---|---|---|---|---|
| Docker sshd（本機） | 逐筆 read | 0.12s | 175.8 MB/s | — |
| Docker sshd（本機） | 並行 read，window 16 | 0.06s | 361.4 MB/s | — |
| `linux-host`（RTT 約 3 ms） | 逐筆 read | 2.16s | 9.7 MB/s | **27%** |
| `linux-host` | 並行 read，window 16 | 0.39s | 53.9 MB/s | **151%** |
| `linux-host` | 並行 read，window 64 | 0.55s | 38.3 MB/s | 108% |
| `linux-host` | 系統 `sftp`（含連線建立時間） | 0.59s | 35.6 MB/s | 100% |

所有下載結果都與原檔逐位元組一致。系統 `sftp` 的時間包含 SSH 連線建立，比較略偏向 Citadel；正式的 500 MB、外部網路測試仍留在 Phase 4（🧑）。

---

## 結論

1. **維持 ADR-2**：Phase 1 繼續使用 Citadel 0.12.0，不自寫 SFTP codec，也不啟動 ADR-3。
2. **檔名採 (a′)**：`SFTPTransport` 介面一律以 `RemotePath`／`RemoteName(raw:)` 表達；Citadel adapter 以 Unicode scalar 檢查 U+FFFD，有則回傳 `.nameUnavailable(displayName:)`，不可操作。項目身分、去重、路徑鍵一律用 `raw`（避免 Swift `String` 把 NFC／NFD 視為相等）。
3. **`listDirectory` 的防護**：呼叫前先自行 `realpath`，結果含 U+FFFD 就失敗；目錄 handle 不會被 Citadel 關閉，需評估以短生命週期的 SFTP 子通道列目錄。
4. **R5 以並行 read 解決**：`download` 內部以有上限的並行 read 實作（window 16 為起點），`SFTPFile` 的 Sendable 與關閉時序在 Phase 1 驗證。
5. **升級到 (b) 的觸發條件**：見第 2 輪 B 點（實際需要操作非 UTF-8 路徑；Citadel 在 SFTP 層出現無法在 adapter 補救的錯誤；調校後 500 MB 下載仍低於系統 `sftp` 的 70%）。
6. **需使用者確認**（§7「修改公開型別語意」）：`realpath` 改為接收／回傳 `RemotePath`、`listDirectory` 改為回傳 `[RemoteDirectoryEntry]`、`RemotePath` 增加 `.currentDirectory`。
