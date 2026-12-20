import Cocoa
import CryptoKit

/// 只用于 Token 统计。手动套餐与本机 ZCode 账号必须逐对确认，绝不作为用卡归属证明。
enum GLMUsageScope: Equatable {
    case unavailable
    case automatic(String)
    case needsConfirmation(String)
    case confirmed(String)

    static let preference = "usage.confirmedPair.v1"

    var includesLocal: Bool {
        switch self {
        case .automatic, .confirmed: return true
        case .unavailable, .needsConfirmation: return false
        }
    }

    var pair: String? {
        switch self {
        case .needsConfirmation(let id), .confirmed(let id): return id
        default: return nil
        }
    }

    static func resolve(context: GLMQuotaHistoryContext?, owner: String?, confirmation: String?) -> Self {
        guard let context, let partition = context.partition else { return .unavailable }
        // 直连/关联 OAuth 本身来自 ZCode 同源登录，保留原自动读取路径。
        if context.mode == .oauth { return .automatic(partition) }
        guard let owner, !owner.isEmpty else { return .unavailable }
        let data = Data("glm-usage-pair-v1|\(partition)|\(owner)".utf8)
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return confirmation == id ? .confirmed(id) : .needsConfirmation(id)
    }

    static func current(_ credential: CredStore.TypedPlanCredential) -> Self {
        guard !GLMPreviewMode.current.enabled, let context = credential.context else { return .unavailable }
        var owner: String?
        if context.mode == .apiKey, let record = CredStore.credentialRecord() {
            // 不依据邮箱、套餐名称或 Key 前缀猜测身份。只读取当前 ZCode 的同源账号标识。
            if let raw = record["oauth:bigmodel:access_token"], !raw.isEmpty {
                owner = CredStore.directOAuthHistoryIdentity(record: record).map { "direct|" + $0 }
            } else if let raw = record[GLMLinkedBigModel.credentialKey],
                      let plain = CredStore.decrypt(raw), let linked = GLMLinkedBigModel.parse(plain),
                      let id = linked.customerId {
                owner = "linked|" + id
            }
        }
        return resolve(context: context, owner: owner,
                       confirmation: UserDefaults.standard.string(forKey: preference))
    }

    /// 仅保存当前组合的不可逆摘要。切换连接或登录身份后，旧确认不能匹配新组合。
    static func setConfirmed(_ enabled: Bool, for expected: Self) -> Bool {
        guard !GLMPreviewMode.current.enabled, let id = expected.pair,
              current(CredStore.loadPlanCredentialTyped()) == expected else { return false }
        if enabled { UserDefaults.standard.set(id, forKey: preference) }
        else { UserDefaults.standard.removeObject(forKey: preference) }
        return true
    }
}

extension AppDelegate {
    func clearUsageWindows() {
        usage.tokensToday = nil; usage.tokens7d = nil; usage.tokens30d = nil; usage.dailyTokens = nil
        tokensTodayLastOK = nil; tokens7dLastOK = nil; tokens30dLastOK = nil; dailyLastOK = nil
        usage.tokensTodayError = nil; usage.tokens7dError = nil; usage.tokens30dError = nil
        usage.dailyTokensError = nil; usage.tokensError = usage.toolsError
        localModelStats = [:]; localModelStatsLastOK = nil; localModelStatsError = nil
        dailySelectedIndex = nil; dailyBaselineDay = nil
    }

    func bindUsageScope(_ next: GLMUsageScope) {
        guard usageScope != next else { return }
        clearUsageWindows()
        usageScope = next
        usageGeneration &+= 1
    }

    @objc func toggleLocalUsage(_ sender: NSMenuItem) {
        guard !preview, let scope = usageScope, scope.pair != nil,
              sender.representedObject as? String == scope.pair else { return }
        if !scope.includesLocal {
            let alert = NSAlert()
            alert.messageText = "合计当前套餐和本机赠送用量？"
            alert.informativeText = "请确认当前套餐和本机 ZCode 近 30 天的智谱记录属于同一账号。仅补入 Start Plan，付费请求不会重复累加。更换套餐 Key 或 ZCode 账号需重新确认。"
            alert.addButton(withTitle: "确认同一账号并合计")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        guard GLMUsageScope.setConfirmed(!scope.includesLocal, for: scope) else {
            setUpdateMessage("连接已变化，请重新确认", dismissAfter: 5)
            return
        }
        bindUsageScope(GLMUsageScope.current(CredStore.loadPlanCredentialTyped()))
        updateUI()
        refresh(tokens: true, manual: true)
    }
}
