# iPhone 與 Apple Watch 配套 App：設計草稿

狀態：草稿，等可行性驗證（見最後一節）。

## 目標

**第一版**

- 從 iPhone、Apple Watch、控制中心、動作按鈕、Siri 或「捷徑」：立即鎖定 Mac、暫停（15 分鐘到 4 小時）、恢復、查看狀態。
- Mac 自動鎖定、或在裝置不在時被手動解鎖，iPhone 收到通知。

**第二版**

- **Face ID 核准解鎖**：Mac 螢幕被喚醒時，iPhone 鎖定畫面跳出通知，用 Face ID 核准後 Mac 才解鎖。不再單憑訊號強弱判斷。
- **加密的在場證明**：Mac 出挑戰，iPhone 或 Apple Watch 用配對時交換的金鑰回答。訊號可以偽造，金鑰不行；也可以要求「手錶戴著且已解鎖」才回答。

**之後再說**

- 不在藍牙範圍內也能遠端鎖定（走 iCloud／CloudKit）。

## 連線方式：藍牙，Mac 當週邊

| 方案 | 優點 | 缺點 |
|---|---|---|
| **藍牙，Mac 當週邊（選這個）** | 不用網路、不用帳號；Apple Watch 也能直接連 | 只在藍牙範圍內 |
| 藍牙，iPhone 當週邊 | iPhone 背景廣播較省電 | **Apple Watch 不能當週邊**，手錶只能透過 iPhone 轉送 |
| 區網（Bonjour） | 範圍是整個網路 | watchOS 不能用低階網路與 Bonjour；要同一個 Wi-Fi |
| iCloud（CloudKit） | 人在外面也能用 | 延遲數秒；Mac 要開 iCloud 權限並使用配置描述檔；要有網路 |

Presence 本來就用藍牙偵測裝置，所以 Mac 端再加一個 `CBPeripheralManager` 廣播 Presence 的服務；iPhone 和手錶當中央端連過來，寫入指令、訂閱狀態。

## 配對與安全

1. 在 Mac 的 Presence 按「配對 iPhone」，畫面顯示 QR code，內容是服務識別碼、Mac 名稱和一把隨機產生的 256 位元金鑰。
2. iPhone App 掃描後把金鑰存進鑰匙圈，再用 WatchConnectivity 傳給手錶。
3. 每個指令都用 AES-GCM（CryptoKit）加密並驗證，內含時間戳記與一次性亂數；Mac 拒絕超過 30 秒或重複使用過的指令。
4. Mac 回傳的狀態也加密，旁人掃描藍牙看不到你在不在座位上。
5. 可以在 Mac 上撤銷任何一台已配對的裝置。

6. **解鎖前的加密確認**：Mac 要輸入密碼前，在狀態通知裡帶一個隨機 16 位元組的挑戰（`LinkStatus.challenge`），iPhone 收到就用 `LinkCommand.confirm` 加密送回。Mac 只接受時限內（12 秒）、同一個挑戰的第一個回應（`PresenceChallenge`）。還沒連上的裝置在時限內連上時，挑戰會附在打招呼的回覆裡一起送過去；時限過後一分鐘內才連上，就再試一次。

**沒有解決的問題**：中繼攻擊。攻擊者可以把你手機和 Mac 之間的藍牙訊號轉送到遠處。Apple 內建的手錶解鎖用測距防這種攻擊，第三方 App 拿不到同樣的能力。所以 Face ID 核准仍然需要你本人操作，而不是全自動。

## 專案結構

都放在 Presence 這個 repo：

- `Packages/PresenceLink`：三個平台共用的指令格式、加密、藍牙 UUID、配對內容。
- `Presence`（macOS）：新增配對畫面與藍牙週邊服務。
- `PresenceRemote`（iOS）：App 本體、控制中心按鈕、小工具、App Intents。
- `PresenceRemote Watch`（watchOS）：App 與錶面複雜功能。

## 可行性驗證結果（2026-10-14，iPhone 18 Pro、iOS 27.0.1、macOS 26.7）

測試程式：Mac 端是 Presence 的 `LinkPeripheral`（啟動參數 `-PresenceLinkSpike YES`），iPhone 端是 `Remote/` 的測試 App；用 iPhone Use 自動操作。

| # | 項目 | 結果 |
|---|---|---|
| 1 | Presence 一邊掃描、一邊當週邊廣播 | ✅ 同時運作，不需要額外的藍牙權限 |
| 2 | iPhone App 在前景找到 Mac 並送指令 | ✅ 從找到到可收送約 1.6 秒；連著時一來一回 64 毫秒 |
| 3a | App 在背景，從 Spotlight 執行「Ping Mac」捷徑 | ✅ 50 毫秒，不會打開 App |
| 3b | App 已被結束，從捷徑冷啟動 | ✅ 44 毫秒（系統保留了連線並交還給 App） |
| 3c | Mac 端重開，連線真的斷掉 | ✅ Mac 重新廣播後約 1.5 秒，iPhone 自動重連並在背景叫醒 App；之後捷徑 34 毫秒 |
| 5 | App 在背景或已被結束時收 Mac 的通知 | ✅ 照樣收到；系統會為了通知在背景啟動 App |
| 4 | Apple Watch（Ultra 2、watchOS 27.2）直接連 Mac | ⚠️ 凌晨測試時 **iPhone 連著，手錶就連不上**（連續 3 次、每次 15 秒都停在連線中）；iPhone 斷開後手錶 0.9 秒連上，ping 207 毫秒。早上 09:00 重測，iPhone 連著時手錶也連上了（搜尋 1.4 秒、連線 2.2 秒、指令 107 毫秒）。原因還不確定 |
| 6 | 手錶經由 iPhone 轉送（WatchConnectivity） | ❌ 第一版失敗：手錶 App 是單獨安裝的，iPhone 的 `isWatchAppInstalled` 一直是 false，iPhone 從沒轉送。改成把手錶 App 包進 iPhone App（Embed Watch Content）後，iPhone 已認得手錶 App；轉送本身還沒驗證 |

**加密確認實測（10:13–10:14）**：
- Presence Remote 在前景時，從發出挑戰到確認完成 471 毫秒（含 iPhone 重新連線後的打招呼）。
- 在背景時 58 毫秒；iPhone 在背景也會自動重連並回應。
- 但 Mac 上的 Presence 重開後，背景的 iPhone 約 36 秒後才發現服務變了。

**踩到的坑**：
- **Mac 上的 Presence 重開時，iPhone 的連線不一定會斷**，服務卻重建了。iPhone 沿用快取的特徵寫入，打招呼就石沉大海；第一版還因此把自己的 Mac 列入黑名單，直到 App 重開都連不上。現在：
  - 每次連上都重新查詢服務。
  - 收到 `didModifyServices` 就重新打招呼。
  - 驗證過的 Mac 打招呼逾時，只斷線重連。
- 系統冷啟動 App 時會交還仍然連著的 Mac（state restoration），這時要重新取得服務與特徵，不能因為「已經連著」就跳過，否則會一直等不到就緒。

**Mac 當週邊可能同時只接受一台裝置連線**（凌晨重現 3 次，早上又沒重現）。為了保險，正式版：

- iPhone 保持連線，負責收通知，也代手錶轉送指令。手錶透過 WatchConnectivity 經由 iPhone 送指令。
- iPhone 不在身邊、或沒連著時，手錶才直接連 Mac，用完就斷，把連線讓回給 iPhone。
- 手錶 App 在背景不能掃描藍牙，直接連線只在 App 開著時有效。

**手錶 App 一定要包在 iPhone App 裡。** 只用 `devicectl` 把手錶 App 單獨裝到手錶上，即使設了 `WKCompanionAppBundleIdentifier`，iPhone 端的 WatchConnectivity 仍然認為手錶 App 沒裝，也就收不到手錶的訊息。另外手錶 App 剛啟動時 `isReachable` 會先是 false，要等一下才變 true，太早送指令就會一律改走直接連線。

**結論**：藍牙、Mac 當週邊的架構可行，而且背景行為比預期好。正式版只要在斷線時登記待命連線，Mac 一回到範圍內，系統就會自動連上，不需要 App 一直在跑。

**還要注意**：

- 驗證版每 30 秒送一次心跳，會頻繁叫醒手機上的 App；正式版只在狀態改變時通知。
- 電量影響還沒量。
- 「使用者手動從 App 切換器滑掉 App」時，系統不會再為藍牙事件叫醒它（這是 iOS 的規則），通知會收不到，直到下次打開 App。

## 連線自己修復（2026-11-28）

使用者回報：解鎖正常，但簡報筆、觸控板常顯示連不上，重新配對最快好。

- **解鎖跟遙控是兩條路。** 解鎖靠 Mac 掃描手機、手錶的藍牙訊號，不用連線；遙控要手機連進 Mac、打招呼驗證過才算連上。所以解鎖正常不代表這條連線是好的。
- **手機紀錄（11-14～11-16，`link-log.txt`）：** 132 次斷線，連著的時間中位數 9 秒；重連中位數 20 秒，49 次超過 30 秒、24 次超過 2 分鐘，Mac 就在旁邊。20 次連上了但 Mac 沒回應打招呼。11-28 當天連線是穩的，重現不出來；底層為什麼斷（之前查到的 reason 708 連線逾時）還是沒找到根因。
- **App 這邊確定不對的地方（已修）：**
  - 斷線後只對記住的那台 Mac 掛待命連線乾等，系統不保證多快連上，也從不重新搜尋。重新配對剛好是「取消舊連線＋重新搜尋」，所以它最快。現在等 3 秒還沒連上就同時搜尋，搜尋到就取消再連（`LinkCentral.scanForKnownMac`）。
  - 搜尋到就取消重連不能太急：建立連線要 1.6～2 秒，實測設 0.05 秒時每次都把建立中的連線打斷，永遠連不上。所以每取消一次，下一次等更久：3、7.5、15 秒（`LinkRecovery.scanDelay`）。
  - 等連線的指令，底層再斷一次就在 30 毫秒內回報「連不上 Mac」（`failWaiters` 把所有等待的都放棄）。現在會自己重連的斷線不放棄等待；送出後才斷線的，時限內用同一個編號重送（Mac 同一個編號只收一次，不會翻兩頁）。逾時只放棄自己那一筆。
  - 打招呼沒回覆要等 5 秒才斷線重來。現在 2 秒先重送一次。
  - 連上之後查服務、訂閱、打招呼任何一步卡住都沒有期限（例如訂閱失敗只寫一行紀錄）。現在整段 10 秒沒完成就斷掉重連。
  - 被當成「不是自己的 Mac」的清單，換配對也不清。現在換配對就清掉。
  - App 回到前景不會主動連。現在會（`LinkCentral.refresh`）。
  - Mac 端：斷線時系統不一定回報取消訂閱，舊的連線物件和沒送完的片段會留到下一條連線。現在打招呼、重新訂閱都重建（`LinkService`）。**這項要發 Mac 新版才生效。**
- **實測（2026-11-28，開發版）：** `-PresenceLinkChaos 15` 每 15 秒自己斷線：待命連線 1.6～2.0 秒連回；加 `-PresenceLinkScanAfter 0.5` 逼出搜尋那條路：2.1～2.6 秒連回。斷線當下按翻頁，連回來後照樣完成。
- **下次再發作時看紀錄：** 現在每次斷線會記系統給的錯誤碼、卡在哪一步、斷了幾秒才連回來，用哪條路連回來的。`xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier com.chung.presence.remote --source Documents/link-log.txt --destination <檔案>`。
- **獨立審查後補的（同一天）：** 重送時 Mac 其實做過了的話，舊做法會白等到時限。Mac 現在認得「時限內重複的編號」，不再做一次、只回覆現在的狀態（`ReplayGuard.isDuplicate`）；舊版 Mac 會拒收，手機收到拒收就馬上結束等待（`didWriteValueFor`）。另外：開始連線時一律停掉搜尋（不然連上後還在空轉）、每次重新驗證都重置片段重組、Mac 重建連線時訊息編號接著用、舊連線上送過的在場確認重連後再帶一次（`PresenceChallenge.forget`）、時限剛好用完才連上就不送。
- **還沒驗證的：** 最後這一版的斷線重連沒有在實機再跑一次（手機螢幕關了，測試用的自斷線不會跑），只確認了啟動連線與指令正常；Mac 端的改動要換上新版 Mac App 才測得到。

### 第二輪審查後補的（2026-11-28）

- 搜尋備援有上限：搜尋 20 秒沒找到 Mac 就停，隔 15、30、60、120 秒、最長 5 分鐘再試（`LinkRecovery.scanWindow`、`rescanDelay`）。筆電留在公司時手機不會整晚搜尋；打開 App 或送指令時不等，馬上搜尋。
- 等連線的指令照順序叫醒（原本用字典，先「暫停」再「恢復」可能反過來送）。
- 時限先到、等待還沒登記的時間差：記在 `abandoned`，登記時直接放棄，不會逾時後才送出去或永遠不回傳。
- 取消待命連線後重連同一台，舊的回報晚到時不當成斷線（`p.state == .connected` 就略過）。
- 一般搜尋前放掉已經斷線的那一台，不然搜尋到的都被略過、停在搜尋中。
- 系統交還的搜尋先停掉再決定要不要搜尋。
- Mac 對重送的指令回覆時帶上原本的拒絕原因（`ReplayGuard.recordRefusal`）。
- 沒修、記著：兩次重送之間 Mac 的 Presence 剛好重開，指令會做兩次（去重只在記憶體裡）；拖曳中斷線時「放開滑鼠鍵」會被丟掉，Mac 端有沒有自己放開還沒查。
- 打開 App 的第一次嘗試不等滿 3 秒：待命連線先等 0.2 秒就同時搜尋（`LinkRecovery.eagerScanDelay`，`refresh(eager:)`）。Mac 的 Presence 重開後記住的那台常連不上，實測冷啟動從 5.5 秒變 3.2 秒（其中 2.6 秒是藍牙建立連線本身）；系統已經連著時照舊約 0.3 秒。只用在這次斷線的第一次，之後照 3、7.5、15 秒。
