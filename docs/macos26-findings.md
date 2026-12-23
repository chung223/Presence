# BLE 驗證結果（macOS 26.7，Apple Silicon，2026-10-13）

驗證工具原始碼在 `Sources/`。原始紀錄檔含密碼長度，已刪除；以下是整理後的結論。

## 確定可用

| 項目 | 結果 | 對正式版的影響 |
|---|---|---|
| 純選單列 App（`LSUIElement = YES`）掃描藍牙 | 可以，每秒約 30 筆廣播 | 不需要舊版切換 Dock 圖示的繞法 |
| 鎖定期間掃描 | 持續，沒有中斷 | 鎖定時可以照常偵測手機靠近 |
| 主動連線後讀 RSSI | 約 1 秒連上，`readRSSI` 正常 | 主動模式可以保留 |
| `SACLockScreenImmediate`（私有） | 成功，約 0.2 秒後收到鎖定通知 | 保留，集中在一個檔案 |
| `CGSSessionScreenIsLocked` | 鎖定時才有這個鍵，值為 1 | 判斷是否鎖定的主要依據 |
| 鎖定時的前景 App | `com.apple.loginwindow` | 打字前與打字中的防護條件 |
| `IOPMAssertionDeclareUserActivity` 喚醒螢幕 | 0.1～0.2 秒亮起 | 解鎖前一定要先喚醒 |
| `pmset displaysleepnow` | 立即關螢幕 | 取代舊版的 IODisplayWrangler |
| MediaRemote 送出暫停 | 有效 | 可以暫停播放 |
| ⏯ 媒體鍵（NX_KEYTYPE_PLAY） | 有效，可切換播放與暫停 | 備用 |

## 自動解鎖：唯一成功的做法

喚醒螢幕 → 等 `screensDidWake` → 再等 0.5 秒 → 用全系統鍵盤事件（keycode 49 帶 Unicode 字串，每段 20 字）打密碼 → 按 Enter（**keycode 52**）。打完 0.9 秒後解鎖。

正式版要加上：每段字元送出前、以及按 Enter 前，都確認「仍是鎖定」且「前景是 loginwindow」。

## 不能用 / 不要用

| 項目 | 結果 |
|---|---|
| 讀 `/Library/Bluetooth/*.db` 取得名稱與 MAC | 系統拒絕存取（authorization denied）。名稱改用 CoreBluetooth 提供的 |
| IODisplayWrangler `IORequestIdle` 關螢幕 | 回傳成功但螢幕不會關（#169、#84） |
| MediaRemote 查詢是否正在播放 | 永遠回報沒在播放（macOS 15.4 起的限制） |
| 用安全輸入（`kCGSSessionSecureInputPID`）判斷密碼框是否就緒 | 不可靠：螢幕關著時反而由 loginwindow 持有，喚醒後 0.1 秒內就放掉 |
| 鎖定畫面送 Esc | 會把螢幕直接關掉（舊版在螢幕保護程式狀態下會送 Esc） |
| 鎖定後 8 秒才打字 | 鎖定約 5 秒後系統會自動關螢幕，關著時打字無效 |

## 重現的問題

- **#182 密碼外洩**：不檢查就打字時，假字串和 Enter 送到了解鎖後的前景 App（一次是 Claude，一次是誘餌框）。加上「鎖定＋前景是 loginwindow」檢查後一個字都沒送。

## 跟「用 Apple Watch 解鎖」並行

2026-10-14 09:37 的系統紀錄：螢幕亮起後 loginwindow 顯示「正在透過Apple Watch解鎖⋯」，約 2.1 秒後解鎖。這段期間密碼欄是隱藏的，太早打字只會跟它搶。所以「輸入密碼」模式在叫醒螢幕後先等一下（同時進行 iPhone 加密確認），還鎖著才打字。

三次實測，從「正在透過Apple Watch解鎖⋯」到解鎖分別是 2.1、2.5、3.0 秒；10:51 那次剛好在 3 秒的等待結束時才解開，跟 Presence 打字撞在一起（Presence 發現已解鎖就停止輸入，沒有出錯）。（2026-12-23 更正：讀得到有沒有開，見下一段。）當時以為讀不到，所以等待時間自動調整：
- 預設 5 秒。
- 連續 3 次都是 Presence 打字才解開，改成 1.5 秒。
- 再看到系統自己解開（含打字途中被解開），恢復 5 秒。

### 讀得到手錶解鎖的狀態（2026-12-23）

`SCDynamicStore` 的 `com.apple.sharing:/AutoUnlock/Enabled` 與 `…/InProgress`，以 uid 為鍵，一般權限就能讀（`WatchUnlockState`）。所以改成看狀態決定（`WatchUnlockWait`，PresenceCore）：
- 沒開手錶解鎖：最短等 1.5 秒就打字，不用每次都等滿 5 秒。
- 正在解鎖（`InProgress` 是 1）：等它結束再決定，打第一段字之前再看一次。
- 讀不到、或開著但一直沒開始：照舊等 5 秒；連續 3 次由 Presence 解開就縮短。
- **還沒驗證**：手錶真的在解鎖時 `InProgress` 會不會變 1，只讀到閒置時的 0。讀不到或卡住時都會退回「等 5 秒」，不會因此不解鎖。

打字前固定多等的 0.5 秒也改成「螢幕亮滿 0.5 秒」，前面等手錶、等 iPhone 時已經亮很久的就不再多等。

## 誤按的那一個字（2026-12-23）

坐下時習慣先按一下空白鍵，那個字會留在密碼欄，接著打密碼就會錯一次。系統的按鍵次數（`CGEventSource.counterForEventType`）看得出來只多了一下，所以打密碼前先送一個 Delete（一樣先確認「鎖著、前景是 loginwindow」）。按兩下以上就當作你自己在打，這次不自動輸入。**刪除鍵在真的鎖定畫面上還沒驗證**，沒作用的話跟以前一樣打錯一次。

## Apple Watch 的廣播很稀疏

2026-10-14 11:00 實測：手錶放下、螢幕暗著時，Mac 大約 5 到 10 秒才收到一筆手錶的廣播。原本「4 秒內至少 3 筆」才算回來，所以你已經坐回座位，Presence 還一直認為你不在；最後是你按鍵盤叫醒螢幕，macOS 的手錶解鎖才開始（這次花了 8.5 秒）。

現在判斷「靠近」時，4 秒內不到 3 筆就改看 12 秒內最近的 3 筆，中位數仍要過解鎖門檻，而且最新一筆要在 4 秒內（舊訊號不算你還在）。判斷「離開」的規則不變。

## 睡眠醒來時，藍牙週邊的服務不會被清掉

2026-10-25 的系統紀錄（bluetoothd）：Mac 每次睡眠，Presence 的 `CBPeripheralManager` 收到狀態「Off」，醒來收到「On」，但之前加入的服務還留在 GATT 資料庫裡。0.3.1 以前醒來就再加一份，15:06 到 19:24 疊了 14 份。iPhone 訂閱最舊的那份，Mac 的回覆從最新那份送出，bluetoothd 記下「Client config went away while waiting to send update!」就丟掉了。手機一直停在「還沒有收到 Mac 的狀態」，每 7 秒重連一次；只有重新配對才會好，因為 Mac 取消最後一個配對時會整個關掉藍牙週邊。

現在 Mac 醒來重新加入服務前先 `removeAllServices()`。iPhone 與手錶遇到多份服務時，每一份的狀態都訂閱，所以連還沒更新的 Mac 也收得到回覆。

## 執行位置

- **不要從外接硬碟執行。** 2026-10-14 06:48 Mac 進入睡眠時，從外接 SSD 的 build 資料夾執行的 Presence 收到 SIGBUS 結束（`Process exited … SIGBUS(10)`），沒有當機報告，醒來後也不會自己重開。同一時間 USB 儲存裝置正在進入省電；推測是睡眠時讀不到執行檔。日常使用要裝在內建硬碟的 `/Applications`。
- **意外結束後由 launchd 重開。** 「登入時自動啟動」改用 App 內附的 LaunchAgent（`Contents/Library/LaunchAgents/com.chung.presence.agent.plist`，`KeepAlive.SuccessfulExit = false`）。2026-10-14 實測：
  - `kill -BUS` 後 4 秒內重開，事件紀錄出現「上次沒有正常結束」。
  - 從選單或 `NSRunningApplication.terminate()` 結束（exit 0）不會重開。
  - 之後自己打開時會 `launchctl kickstart`，交回給 launchd 那份。
  - 打開另一份拷貝時，那份會自己結束，請正在跑的打開主視窗。
  - 從 `/Applications` 啟動時，舊的一般登入項目會自動轉成 LaunchAgent；輔助使用、藍牙、鑰匙圈權限都沿用，沒有跳出對話框。
- **交接用 SIGTERM，不用 Apple Event。** Presence 開了 hardened runtime 又沒有 `com.apple.security.automation.apple-events`，`NSRunningApplication.terminate()` 有時送不到（tccd：`requires entitlement com.apple.security.automation.apple-events`），只好強制結束，launchd 又把它當意外重開，反而把要接手的那個結束掉。現在 Presence 收到 SIGTERM 會走正常結束流程（結束碼 0），launchd 不會重開。
- **關掉自動終止**（`NSSupportsAutomaticTermination = NO`）：系統紀錄顯示 Presence 被標成沒有視窗時可以自動終止（`_kLSApplicationWouldBeTerminatedByTALKey=1`），那算正常結束，launchd 不會重開。
- **開發時跑 build 版本**要加 `--args -PresenceTakeOver YES`，否則它會讓位給正在跑的那份。測完結束它，再用 `launchctl kickstart gui/$(id -u)/com.chung.presence.agent` 叫回 `/Applications` 那份。

## 尚未驗證

- 系統睡眠與醒來：計時器是否暫停、醒來多久收到第一筆手機訊號。
- 「只送給 loginwindow」（`CGEventPostToPid`）能不能解鎖：第三輪在它之前就成功了，沒跑到。
- Enter 用 keycode 36 是否也可以。
