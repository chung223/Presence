import Foundation
import PresenceLink
import WatchConnectivity

/// iPhone ↔ Apple Watch：把配對與最新狀態同步給手錶，並代手錶把指令送到 Mac。
///
/// Mac 當藍牙週邊同時只接受一台連線，iPhone 平常一直連著，所以手錶的指令經由 iPhone 轉送最可靠。
final class WatchBridge: NSObject {
    /// 新版手錶會附上整個 `LinkRequest`；舊版只有指令，是 nil。
    /// 回傳 nil：iPhone 斷線中，已經有一筆翻頁在等連回來，這一筆沒有送。
    var onCommand: ((LinkCommand, LinkRequest?) async -> Result<LinkStatus, LinkCentral.Failure>?)?

    /// 要不要送、送什麼都由它決定；最新的配對、狀態、Pro 也記在裡面。
    private var state = WatchSync()
    /// 小變動等一下再送。
    private var waiting: Task<Void, Never>?
    /// 上次寫進紀錄的「無法同步」原因：沒有手錶的人不要每則狀態都寫一行。
    private var loggedObstacle: String?
    private var loggedPro: Bool?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// 重要的變化（配對、鎖定、暫停、在不在附近、Pro）立刻送，小變動最多 5 秒一次，沒變不送。
    /// `status` 是 nil 就沿用上次的。
    func sync(pairing: PairingInfo?, status: LinkStatus?) {
        // 手錶靠這個決定簡報遙控能不能用（手錶自己也查 App Store，但開發時的測試購買只在 iPhone 上）。
        // 還沒讀完購買狀態就不要送：系統在背景重開 App 時，一開始 isPro 還是 false，
        // 送過去手錶就以為沒有 Pro、跳出付費畫面（2026-10-17 使用者遇到）
        let pro = ProStore.shared.loaded ? ProStore.shared.isPro : nil
        follow(state.update(pairing: pairing, status: status, pro: pro, at: Date()))
    }

    private func follow(_ decision: WatchSync.Decision) {
        switch decision {
        case .skip:
            break
        case .wait(let seconds):
            guard waiting == nil else { return }
            waiting = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let self else { return }
                waiting = nil
                follow(state.decision(at: Date()))
            }
        case .send:
            waiting?.cancel()
            waiting = nil
            sendLatest()
        }
    }

    /// 系統的同步是整份取代，所以每次都送完整的一包。沒送成就不記，下一則狀態或手錶裝好 App 時再送。
    private func sendLatest() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            let obstacle = "啟用=\(session.activationState.rawValue) 配對=\(session.isPaired) 已安裝=\(session.isWatchAppInstalled)"
            if obstacle != loggedObstacle { LinkLog.write("[iPhone] 無法同步給手錶：\(obstacle)") }
            loggedObstacle = obstacle
            return
        }
        loggedObstacle = nil
        let latest = state.latest
        var context: [String: Any] = [:]
        if let pro = latest.pro {
            context["pro"] = pro
            if pro != loggedPro { LinkLog.write("[iPhone] 告訴手錶 Pro=\(pro)") }
            loggedPro = pro
        }
        if let pairing = latest.pairing {
            // 編碼失敗就整包不送：少了配對，手錶會當成已經解除配對
            guard let data = try? JSONEncoder().encode(pairing) else { return }
            context["pairing"] = data
        } else {
            // 明講已經解除配對。沒有配對、也還不知道有沒有 Pro 的話整包會是空的，
            // 手錶分不出那是解除配對，還是剛裝好、從來沒收到過
            context["unpaired"] = true
        }
        if let status = latest.status, let data = try? WatchMessage.encode(status) { context["status"] = data }
        do {
            try session.updateApplicationContext(context)
            state.markSent(at: Date())
        } catch {
            LinkLog.write("[iPhone] 同步給手錶失敗：\(error)")
        }
    }

    /// 手錶剛裝好（或重新安裝）App：之前送過的已經不在了，整包再送一次。
    private func startOver() {
        state = WatchSync()
        RemoteModel.shared.syncWatch()
    }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        // 啟用之前想送的還沒送出去
        Task { @MainActor in RemoteModel.shared.syncWatch() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        guard session.isWatchAppInstalled else { return }
        Task { @MainActor in self.startOver() }
    }

    /// 手錶送來指令：轉給 Mac，再把 Mac 的回覆交回手錶。
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        nonisolated(unsafe) let reply = replyHandler
        // "request" 有編號與按下的時間；舊版手錶只有 "command"
        let request = (message["request"] as? Data).flatMap { try? WatchMessage.decode(LinkRequest.self, from: $0) }
        let command = (message["command"] as? Data).flatMap { try? WatchMessage.decode(LinkCommand.self, from: $0) }
        guard let command = request?.command ?? command else {
            reply(["error": "bad command"])
            return
        }
        Task { @MainActor in
            LinkLog.write("[iPhone] 收到手錶指令 \(command)")
            guard let onCommand = self.onCommand else {
                reply(["error": LinkCentral.Failure.notPaired.message])
                return
            }
            guard let result = await onCommand(command, request) else {
                LinkLog.write("[iPhone] 手錶指令沒有送：前一筆翻頁還在等")
                // 新版手錶看到 "waiting" 就不會改走自己的藍牙，不然等的那一筆和這一筆會連翻兩頁。舊版只看得懂 "error"
                reply(["error": LinkCentral.Failure.timeout.message, "waiting": true])
                return
            }
            LinkLog.write("[iPhone] 手錶指令結果：\(result)")
            switch result {
            case .success(let status):
                reply(["status": (try? WatchMessage.encode(status)) ?? Data()])
            case .failure(let failure):
                reply(["error": failure.message])
            }
        }
    }
}
