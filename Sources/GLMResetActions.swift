import Cocoa
import CryptoKit

extension AppDelegate {
    /// 列表必须与当前实际登录态一致；身份切换后先刷新再允许确认。
    private func ensureResetSession(_ session: String) -> Bool {
        guard resetCardSession == session else {
            bindResetCardSession(session)
            refreshAfterChange()
            setUpdateMessage("ZCode 登录状态已变化，正在刷新重置卡；本次未发送。", dismissAfter: 8)
            return false
        }
        return true
    }

    // 面板标题行的小重置图标：一类卡可用直接确认；两类都有先选类型；无卡提示
    @objc func onResetCardIcon(_ sender: NSButton) {
        guard !resetUseInFlight else { return }
        if !preview {
            let credential = CredStore.loadResetCredential()
            guard let tokens = credential.tokens else {
                setUpdateMessage("无法核对 ZCode 登录状态：\(credential.error)", dismissAfter: 6); return
            }
            guard ensureResetSession(GLMResetIdentity.session(jwt: tokens.jwt, maas: tokens.maas)) else { return }
        }
        let now = Date()
        let f5 = inventory.selectable(.fiveHour, in: usage.resetCards, now: now)
        let wk = inventory.selectable(.week, in: usage.resetCards, now: now)
        switch (f5.isEmpty, wk.isEmpty) {
        case (true, true):
            setUpdateMessage(inventory.awaiting.isEmpty ? "重置卡：暂无可用" : "卡数待更新，请刷新后重试", dismissAfter: 4)
        case (false, true):
            beginUseReset(.fiveHour)
        case (true, false):
            beginUseReset(.week)
        case (false, false):
            let picker = NSMenu()
            let five = NSMenuItem(title: "使用 5 小时重置卡（\(resetCountText(f5.count, for: .fiveHour))）",
                                  action: #selector(onUseReset(_:)), keyEquivalent: "")
            five.target = self; five.representedObject = ResetCardType.fiveHour.rawValue
            let week = NSMenuItem(title: "使用周重置卡（\(resetCountText(wk.count, for: .week))）",
                                  action: #selector(onUseReset(_:)), keyEquivalent: "")
            week.target = self; week.representedObject = ResetCardType.week.rawValue
            picker.addItem(five); picker.addItem(week)
            picker.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
        }
    }

    // 重置卡使用入口（菜单项 representedObject → 类型）
    @objc private func onUseReset(_ sender: Any) {
        guard let item = sender as? NSMenuItem,
              let raw = item.representedObject as? String,
              let type = ResetCardType(rawValue: raw) else { return }
        beginUseReset(type)
    }

    /// 使用一张重置卡：二次确认 → 写接口 → 刷新对账；绝不自动触发
    private func beginUseReset(_ type: ResetCardType) {
        guard !resetUseInFlight else { return }
        if preview { setUpdateMessage("预览模式：不执行真实重置卡操作", dismissAfter: 3); return }
        guard let record = CredStore.credentialRecord() else {
            setUpdateMessage("无法读取 ZCode 登录凭证，请检查连接设置。", dismissAfter: 6); return
        }
        let credential = CredStore.resolveResetCredential(record: record)
        guard let (jwt, maas) = credential.tokens else {
            setUpdateMessage("使用\(type.displayName)失败：\(credential.error)", dismissAfter: 5); return
        }
        let session = GLMResetIdentity.session(jwt: jwt, maas: maas)
        guard ensureResetSession(session) else { return }
        let accountOwner = CredStore.resetAccountOwner(record: record, maas: maas)
        let owner = accountOwner ?? GLMResetIdentity.volatileOwner
        let available = inventory.selectable(type, in: usage.resetCards, now: Date())
        guard let nearest = available.first else {
            setUpdateMessage("\(type.displayName)：暂无可用", dismissAfter: 4); return
        }
        // 仅直接 OAuth token 的 user_info 与本次 maas token 同源；关联账号不猜邮箱。
        let confirmation = GLMResetConfirmation(jwt: jwt, maas: maas,
                                                email: CredStore.zcodeAccountEmail(record: record))
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "使用一张\(type.displayName)？"
        alert.informativeText = "\(confirmation.accountDescription)\n该账号可能与面板套餐账号不同。\n\(resetCountText(available.count, for: type))，最近一张 \(Fmt.expires(nearest)) 到期。\n使用后立即重置对应额度窗口，操作不可撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "使用")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard !resetUseInFlight, inventory.selectable(type, in: usage.resetCards, now: Date()) == available else {
            setUpdateMessage("可用卡片已变化，请刷新后重新确认；本次未发送。", dismissAfter: 8)
            return
        }

        // 持锁覆盖读取、发送和结果清理，避免多个进程各生成一个 key。
        let lock: GLMPendingResetStore.Lock
        do { lock = try GLMPendingResetStore.Lock(dir: Self.supportDir) }
        catch {
            setUpdateMessage("无法锁定重置卡记录，请稍后重试；本次未发送。", dismissAfter: 8); return
        }
        let entries: [String: GLMPendingResetStore.Entry]
        do { entries = try GLMPendingResetStore.loadChecked(dir: Self.supportDir) }
        catch {
            setUpdateMessage("无法读取重置卡防重记录，请先检查记录文件；本次未发送。", dismissAfter: 8); return
        }
        // 运行中若文件被移走或替换，即便超期也不能当成空库。
        guard pendingResetKeys.allSatisfy({ type, old in
            entries[type].map { old.samePersistedRecord(as: $0) } ?? false
        }) else {
            setUpdateMessage("重置卡防重记录发生变化，请前往 ZCode 核对余量或使用，并检查记录文件；本次未发送。", dismissAfter: 8); return
        }
        // 在创建未决记录前再次校验确认的登录态及同源身份。
        func confirmationStillValid() -> Bool {
            guard resetCardSession == session, let currentRecord = CredStore.credentialRecord(),
                  let current = CredStore.resolveResetCredential(record: currentRecord).tokens else { return false }
            return confirmation.matches(jwt: current.jwt, maas: current.maas,
                       email: CredStore.zcodeAccountEmail(record: currentRecord))
                && CredStore.resetAccountOwner(record: currentRecord, maas: current.maas) == accountOwner
        }
        guard confirmationStillValid() else {
            refreshAfterChange()
            setUpdateMessage("ZCode 登录状态已变化，请刷新后重新确认；本次未发送。", dismissAfter: 8); return
        }
        let previous = entries[type.rawValue]
        let volatileMatches = previous.map { GLMResetIdentity.matchesVolatile(key: $0.key, session: session) } ?? false
        let decision = GLMPendingResetStore.decision(previous, owner: owner,
                                                     volatileSessionMatches: volatileMatches)
        switch decision {
        case .invalidRecord:
            setUpdateMessage("重置卡防重记录或系统时间异常，请先核对；本次未发送。", dismissAfter: 10); return
        case .expired:
            setUpdateMessage("该重置卡存在超过 7 天的未决请求，请前往 ZCode 核对余量或使用；本次未发送。", dismissAfter: 10); return
        case .unattributed:
            setUpdateMessage("该重置卡存在无法确认账号的未决请求，请前往 ZCode 核对余量或使用；本次未发送。", dismissAfter: 10); return
        case .differentOwner:
            setUpdateMessage("该重置卡有其他账号的未决请求，请前往 ZCode 核对余量或使用；本次未发送。", dismissAfter: 10); return
        case .create, .retry: break
        }
        var prepared = entries
        let isNew = decision == .create
        if isNew { prepared[type.rawValue] = .init(key: UUID().uuidString, createdAt: Date(), owner: owner) }
        guard let entry = prepared[type.rawValue] else { return }
        do { try GLMPendingResetStore.saveChecked(prepared, dir: Self.supportDir) }
        catch {
            setUpdateMessage("无法保存重置卡防重记录；本次未发送。", dismissAfter: 8); return
        }
        pendingResetKeys = prepared
        if isNew && accountOwner == nil { GLMResetIdentity.rememberVolatile(key: entry.key, session: session) }
        // 极短的持久化窗口内也可能切换。新记录尚未发送，可安全撤销；失败则留原记录。
        guard confirmationStillValid() else {
            if isNew {
                do {
                    try GLMPendingResetStore.saveChecked(entries, dir: Self.supportDir)
                    pendingResetKeys = entries
                    GLMResetIdentity.forgetVolatile(key: entry.key)
                } catch { /* 安全保留未决记录 */ }
            }
            refreshAfterChange()
            setUpdateMessage("ZCode 登录状态已变化，请刷新后重新确认；本次未发送。", dismissAfter: 8); return
        }
        resetUseInFlight = true
        setUpdateMessage("正在使用\(type.displayName)…")
        presentPanelForFeedback(trigger: .modalReturn)
        let key = entry.key
        let livePlan = CredStore.loadPlanCredentialTyped()
        bindPlanCredential(livePlan)
        let operationHash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let createdAt = entry.createdAt
        if isNew, let token = historyCoordinator?.capture(requestStartedAt: createdAt) {
            let attributable = livePlan.key.map { token.context.mayAttributeReset(planCredential: $0, resetCredential: maas) } ?? false
            historyResetAttempts[operationHash] = (token, historySnapshot?.state.current?.id, attributable)
        } else if historyResetAttempts[operationHash] == nil,
                  let token = historyCoordinator?.capture(requestStartedAt: createdAt) {
            // Pending from an earlier process has no provable baseline or attribution.
            historyResetAttempts[operationHash] = (token, nil, false)
        }
        let attempt = historyResetAttempts[operationHash]
        if let attempt {
            historyCoordinator?.record(.init(operationHash: operationHash, originalRequestedAt: createdAt,
                responseAt: nil, isWeek: type == .week, result: .requested,
                baselineCycleID: attempt.baseline, attributionProven: attempt.attributable), token: attempt.token)
        }
        Fetcher.useResetCard(jwt: jwt, maas: maas, resetType: type, idempotencyKey: key) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.resetUseInFlight = false
                if let attempt {
                    let current = CredStore.loadPlanCredentialTyped()
                    self.bindPlanCredential(current)
                    let stillAttributable = current.key.map { attempt.token.context.mayAttributeReset(planCredential: $0, resetCredential: maas) } ?? false
                    if outcome.used, attempt.attributable, stillAttributable,
                       let active = self.historyCoordinator?.capture(requestStartedAt: createdAt),
                       active.context == attempt.token.context, active.activation == attempt.token.activation {
                        let tracksHistory = attempt.baseline != nil && attempt.baseline == self.historySnapshot?.state.current?.id
                        self.notePanelReset(type == .week ? .sevenDay : .fiveHour, at: Date(), tracksHistory: tracksHistory)
                    }
                    if outcome.used && type == .week { self.historyCoordinator?.advanceEpoch(ifCurrent: attempt.token) }
                    self.historyCoordinator?.record(.init(operationHash: operationHash, originalRequestedAt: createdAt,
                        responseAt: Date(), isWeek: type == .week, result: GLMHistoryAdapter.operationResult(outcome),
                        baselineCycleID: attempt.baseline, attributionProven: attempt.attributable && stillAttributable), token: attempt.token)
                    if outcome.used || !outcome.retryable { self.historyResetAttempts.removeValue(forKey: operationHash) }
                }
                var cleanupFailed = false
                if outcome.used || !outcome.retryable {
                    var remaining = self.pendingResetKeys
                    remaining.removeValue(forKey: type.rawValue)
                    do {
                        try GLMPendingResetStore.saveChecked(remaining, dir: Self.supportDir)
                        self.pendingResetKeys = remaining
                        GLMResetIdentity.forgetVolatile(key: key)
                    } catch {
                        // 保留原 key：清理失败时下一次必须继续复用，不能换 key。
                        cleanupFailed = true
                    }
                }
                if outcome.used {
                    if self.resetCardSession == session {
                        self.inventory.used(type)
                        self.updateUI()
                    }
                    self.setUpdateMessage(cleanupFailed
                        ? "已使用\(type.displayName)，但防重记录清理失败；请检查记录文件。"
                        : "已使用\(type.displayName) ✓", dismissAfter: cleanupFailed ? 8 : 3)
                } else {
                    let message = cleanupFailed
                        ? "\(type.displayName)请求未完成，防重记录清理失败；请检查记录文件。"
                        : outcome.retryable
                            ? "\(type.displayName)使用结果待确认，请先核对余量。重试时会沿用原请求。"
                            : "使用\(type.displayName)失败：\(outcome.error ?? "未知错误")"
                    self.setUpdateMessage(message, dismissAfter: 8)
                }
                // 捕获锁直到异步回调完成，随后在闭包释放时解锁。
                withExtendedLifetime(lock) {}
                // 成功/失败都刷新额度与卡数：成功立刻反映新窗口，结果未知用于对账
                self.refreshAfterChange()
                // 服务端从确认用卡到额度接口反映新窗口可能有秒级延迟：成功后 3 秒补刷一次，避免用量条短暂停在旧值
                if outcome.used {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        self?.refreshQuotaAfterReset()
                    }
                }
            }
        }
    }
}
